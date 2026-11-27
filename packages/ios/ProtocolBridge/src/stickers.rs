use base64::{engine::general_purpose::STANDARD, Engine};
use image::{
    codecs::gif::{GifEncoder, Repeat},
    Delay, Frame, Rgba, RgbaImage,
};
use md5::{Digest, Md5};
use roxmltree::{Document, ParsingOptions};
use serde_json::{json, Value};
use std::sync::OnceLock;
use wechat_protocol::{
    media::{validate_sticker_url, StickerDescriptor},
    wire::{self, AddMessage},
};

pub(crate) const MAX_PACKET: usize = 24 * 1024;
pub(crate) const MAX_GIF: usize = 512 * 1024;
pub(crate) const MAX_DOWNLOAD: usize = 2 * 1024 * 1024;
pub(crate) const BUILTIN_COUNT: usize = 3;

/// Tighten the read budget even for preapproved plaintext CDN endpoints.
pub(crate) struct BoundedRead<'a> {
    pub(crate) inner: &'a dyn wechat_protocol::transport::HttpTransport,
    pub(crate) exact_length: usize,
}

impl wechat_protocol::transport::HttpTransport for BoundedRead<'_> {
    fn send<'a>(
        &'a self,
        mut request: wechat_protocol::transport::HttpRequest,
    ) -> wechat_protocol::transport::TransportFuture<
        'a,
        anyhow::Result<wechat_protocol::transport::HttpResponse>,
    > {
        request.max_response_bytes = request.max_response_bytes.min(self.exact_length);
        self.inner.send(request)
    }
}

pub(crate) fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Md5::digest(bytes))
}

pub(crate) fn valid_image(bytes: &[u8], sending: bool) -> bool {
    let limit = if sending { MAX_GIF } else { MAX_DOWNLOAD };
    if bytes.is_empty()
        || bytes.len() > limit
        || !(bytes.starts_with(b"GIF87a")
            || bytes.starts_with(b"GIF89a")
            || bytes.starts_with(b"\x89PNG\r\n\x1a\n")
            || bytes.starts_with(&[0xff, 0xd8, 0xff]))
    {
        return false;
    }
    let Ok(info) = wechat_media::inspect_image(bytes) else {
        return false;
    };
    (!sending || info.content_type == "image/gif")
        && matches!(
            info.content_type.as_str(),
            "image/gif" | "image/png" | "image/jpeg"
        )
        && (1..=512).contains(&info.width)
        && (1..=512).contains(&info.height)
        && (1..=60).contains(&info.frames)
        && (u64::from(info.width) * u64::from(info.height) * u64::from(info.frames)) <= 12_000_000
}

#[derive(Default)]
struct Offer {
    digest: Option<String>,
    descriptor: Option<StickerDescriptor>,
}

fn offer(message: &AddMessage, account: &str) -> Option<Offer> {
    if message.message_type != 47 || (message.from != account && message.to != account) {
        return None;
    }
    let text = message.content_text.as_deref()?;
    if text.len() > MAX_PACKET {
        return None;
    }
    let input = crate::message_projection::group_sender(message, account)
        .and_then(|sender| text.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(text);
    offer_from_xml(input)
}

fn offer_from_xml(input: &str) -> Option<Offer> {
    if input.len() > MAX_PACKET { return None; }
    let doc = Document::parse_with_options(
        input,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 96,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    if !root.has_tag_name("msg") {
        return None;
    }
    let mut nodes = root.children().filter(|child| child.has_tag_name("emoji"));
    let n = nodes.next()?;
    if nodes.next().is_some() {
        return None;
    }
    let digest = n
        .attribute("md5")
        .filter(|md5| md5.len() == 32 && md5.bytes().all(|b| b.is_ascii_hexdigit()))
        .map(str::to_ascii_lowercase);
    let descriptor = (|| {
        let url = n.attribute("cdnurl")?;
        validate_sticker_url(url).ok()?;
        let length = n.attribute("len")?.parse::<u64>().ok()?;
        if !(1..=MAX_DOWNLOAD as u64).contains(&length) {
            return None;
        }
        let expires_at = match n.attribute("expiretime") {
            Some(t) => Some(t.parse::<u64>().ok()?),
            None => None,
        }
        .filter(|n| *n > 0);
        Some(StickerDescriptor {
            url: url.into(),
            expected_bytes: length,
            expected_md5: digest.as_ref()?.clone(),
            expires_at,
        })
    })();
    Some(Offer { digest, descriptor })
}

pub(crate) fn embedded_offer(packet: &[u8], content: &str) -> Option<Value> {
    if packet.is_empty() || packet.len() > MAX_PACKET { return None; }
    let item = offer_from_xml(content)?;
    item.descriptor?;
    Some(json!({"digest":item.digest,"protectedPacket":STANDARD.encode(packet)}))
}

pub(crate) fn project(message: &AddMessage, account: &str) -> (Value, bool) {
    let item = offer(message, account).unwrap_or_default();
    let supported = item.descriptor.is_some() && message.raw.len() <= MAX_PACKET;
    (
        json!({"digest":item.digest,"protectedPacket":supported.then(|| STANDARD.encode(&message.raw))}),
        supported,
    )
}

pub(crate) fn descriptor_for(
    packet: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<StickerDescriptor> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    if msg.message_type == 49 {
        let content = crate::message_projection::quoted_media_content(&msg, account, 47)?;
        offer_from_xml(&content)?.descriptor
    } else {
        offer(&msg, account)?.descriptor
    }
}

/// Small original animation assets shared by the composer and offline demo.
pub(crate) fn builtin(index: usize) -> Option<&'static [u8]> {
    type Library = [Option<Vec<u8>>; BUILTIN_COUNT];
    static ITEMS: OnceLock<Library> = OnceLock::new();
    ITEMS
        .get_or_init(|| std::array::from_fn(draw))
        .get(index)?
        .as_deref()
}

fn draw(index: usize) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut writer = GifEncoder::new_with_speed(&mut out, 12);
        writer.set_repeat(Repeat::Infinite).ok()?;
        let palette = [
            [[249, 236, 216], [234, 139, 80], [70, 51, 43]],
            [[225, 244, 239], [60, 166, 136], [29, 76, 68]],
            [[238, 233, 249], [145, 113, 218], [62, 48, 105]],
        ];
        let [background, accent, ink] = palette[index];
        for frame in 0..8 {
            let bounce = [0., 2., 3., 2., 0., -1., -2., -1.][frame];
            let pixels = RgbaImage::from_fn(112, 112, |x, y| {
                let x = x as f32 - 56.;
                let y = y as f32 - 54. + bounce;
                let shape = match index {
                    0 => {
                        let a = x / 35.;
                        let b = -y / 35.;
                        (a * a + b * b - 0.7).powi(3) - a * a * b.powi(3) < 0.
                    }
                    1 => x * x + y * y < 38. * 38.,
                    _ => (x.abs() * 0.85 + y.abs()) < 42. || (y.abs() < 7. && x.abs() < 45.),
                };
                let eyes = (x.abs() - 12.).abs() < 2.6 && (y + 2.).abs() < 3.;
                let smile = x.abs() < 10. && (y - (11. + (1. - x * x / 100.) * 4.)).abs() < 1.3;
                let rgb = if shape && (eyes || smile) {
                    ink
                } else if shape {
                    accent
                } else {
                    background
                };
                Rgba([rgb[0], rgb[1], rgb[2], 255])
            });
            writer
                .encode_frame(Frame::from_parts(
                    pixels,
                    0,
                    0,
                    Delay::from_numer_denom_ms(110, 1),
                ))
                .ok()?;
        }
    }
    valid_image(&out, true).then_some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stock_animations_are_valid_and_distinct() {
        let a = builtin(0).unwrap();
        let b = builtin(1).unwrap();
        assert_ne!(digest(a), digest(b));
        assert_eq!(wechat_media::inspect_image(a).unwrap().frames, 8);
        assert!(builtin(3).is_none());
        assert!(!valid_image(&a[..a.len() - 1], true));
    }

    #[test]
    fn source_is_scoped_and_arbitrary_hosts_are_never_accepted() {
        let msg = |url| {
            crate::fixture_message_kind("peer","own",
          &format!("<msg><emoji len='32' md5='0123456789abcdef0123456789abcdef' cdnurl='{url}'/></msg>"), 12, 1, 47)
        };
        let raw = msg("https://wxapp.tc.qq.com/signed");
        assert!(descriptor_for(&raw, "own", "peer", "12").is_some());
        assert!(descriptor_for(&raw, "other", "peer", "12").is_none());
        assert!(descriptor_for(&raw, "own", "wrong", "12").is_none());
        assert!(descriptor_for(&raw, "own", "peer", "13").is_none());
        let denied = msg("https://localhost/signed");
        assert!(descriptor_for(&denied, "own", "peer", "12").is_none());
        let (card, supported) = project(&wire::decode_add_message(&denied, "own").unwrap(), "own");
        assert!(!supported);
        assert!(card["protectedPacket"].is_null());
    }
}

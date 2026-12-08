//! Conversation-bound voice messages using the upstream SILK/WAVE codec.
use base64::{engine::general_purpose::STANDARD, Engine};
use roxmltree::{Document, ParsingOptions};
use serde_json::{json, Value};
use std::sync::OnceLock;
use wechat_protocol::{
    media::VoiceCdnDescriptor,
    silk,
    wire::{self, AddMessage},
};

pub(crate) const MAX_PACKET: usize = 24 * 1024;
pub(crate) const MAX_ENCODED: usize = 4 * 1024 * 1024;
pub(crate) const MAX_CHUNKS: usize = 512;
pub(crate) const MAX_PCM: usize = silk::MAX_SAMPLES * 2;
pub(crate) const MAX_WAV: usize = 44 + 5 * 60 * silk::SAMPLE_RATE as usize * 2;
pub(crate) const MIN_MS: u32 = 200;
pub(crate) const DEMO_DURATION: u32 = 800;

#[derive(Default)]
pub(crate) struct DownloadOptions {
    pub reservation: Option<u64>,
    pub preserve_encoded: bool,
}

#[derive(Default)]
pub(crate) struct VoiceOffer {
    pub(crate) length: Option<u32>,
    pub(crate) duration_ms: Option<u32>,
    pub(crate) cdn: Option<VoiceCdnDescriptor>,
    pub(crate) inline: Option<Vec<u8>>,
}

impl VoiceOffer {
    pub(crate) fn prefetch_reservation(&self) -> Option<u64> {
        self.inline
            .as_ref()
            .map(|bytes| bytes.len() as u64)
            .or_else(|| self.length.map(u64::from))
            .or_else(|| self.cdn.as_ref().map(|_| 512 * 1024))
            .filter(|bytes| (1..=MAX_ENCODED as u64).contains(bytes))
    }
}

enum State {
    // A later finalized message with the same ID can land normally.
    Pending,
    Cancelled,
    Offer(VoiceOffer),
}

fn offer(msg: &AddMessage, account: &str) -> Option<State> {
    if msg.message_type != 34 || (msg.from != account && msg.to != account) {
        return None;
    }
    let text = msg.content_text.as_deref()?;
    if text.len() > MAX_PACKET {
        return None;
    }
    let xml = crate::message_projection::group_sender(msg, account)
        .and_then(|sender| text.strip_prefix(sender)?.strip_prefix(":\n"))
        .unwrap_or(text);
    let doc = Document::parse_with_options(
        xml,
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
    let mut elements = root.children().filter(|n| n.has_tag_name("voicemsg"));
    let node = elements.next()?;
    if elements.next().is_some() {
        return None;
    }
    match (node.attribute("cancelflag"), node.attribute("endflag")) {
        (Some("1"), _) => return Some(State::Cancelled),
        (None | Some("0"), Some("0")) => return Some(State::Pending),
        (None | Some("0"), None | Some("1")) => {}
        _ => return None,
    }
    let number = |key| node.attribute(key)?.parse::<u32>().ok();
    let length = number("length").filter(|n| (1..=MAX_ENCODED as u32).contains(n));
    let duration_ms = number("voicelength").filter(|n| (1..=300_000).contains(n));
    let cdn = (|| {
        let file_id = node.attribute("voiceurl")?;
        if file_id.is_empty()
            || file_id.len() > 8192
            || !file_id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_-+=.".contains(&b))
        {
            return None;
        }
        let text = node.attribute("aeskey")?;
        if text.len() != 32 || !text.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        let aes_key = (0..32)
            .step_by(2)
            .map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok())
            .collect::<Option<_>>()?;
        Some(VoiceCdnDescriptor {
            file_id: file_id.into(),
            aes_key,
            expected_bytes: length.map(u64::from),
        })
    })();
    let inline = match &msg.inline_data {
        data if (length.is_none() || length == Some(data.len() as u32))
            && data.len() <= MAX_PACKET
            && silk::validate_framing(data).is_ok() =>
        {
            Some(data.clone())
        }
        _ => None,
    };
    Some(State::Offer(VoiceOffer {
        length,
        duration_ms,
        cdn,
        inline,
    }))
}

/// An unfinished or cancelled voice never exposes a playable source.
pub(crate) fn project(msg: &AddMessage, account: &str) -> Option<(Value, bool)> {
    let item = match offer(msg, account) {
        Some(State::Pending) => return Some((json!({"streamState":"pending"}), true)),
        Some(State::Cancelled) => return Some((json!({"streamState":"cancelled"}), true)),
        Some(State::Offer(item)) => item,
        None => VoiceOffer::default(),
    };
    let ready = msg.raw.len() <= MAX_PACKET
        && (item.length.is_some() || item.inline.is_some() || item.cdn.is_some());
    Some((
        json!({
            "durationMS": item.duration_ms,
            "protectedPacket": ready.then(|| STANDARD.encode(&msg.raw))
        }),
        ready,
    ))
}

pub(crate) fn offered(packet: &[u8], account: &str, thread: &str, id: &str) -> Option<VoiceOffer> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(packet, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    let State::Offer(item) = offer(&msg, account)? else {
        return None;
    };
    Some(item)
}

pub(crate) fn encode(pcm: &[u8]) -> Option<(Vec<u8>, u32)> {
    if pcm.is_empty() || pcm.len() > MAX_PCM || !pcm.len().is_multiple_of(2) {
        return None;
    }
    let samples: Vec<i16> = pcm
        .as_chunks::<2>()
        .0
        .iter()
        .map(|p| i16::from_le_bytes([p[0], p[1]]))
        .collect();
    let duration = u32::try_from(samples.len()).ok()? * 1000 / silk::SAMPLE_RATE;
    if !(MIN_MS..=silk::MAX_NOTE_MS).contains(&duration) {
        return None;
    }
    let encoded = silk::encode(&samples).ok()?;
    let frames = silk::validate_framing(&encoded).ok()?;
    (encoded.len() <= silk::MAX_NOTE_BYTES && frames.abs_diff(duration) <= silk::FRAME_MS)
        .then_some((encoded, duration))
}

pub(crate) fn to_wav(encoded: &[u8]) -> Option<Vec<u8>> {
    if encoded.len() > MAX_ENCODED {
        return None;
    }
    let pcm = silk::decode(encoded).ok()?;
    let wav = silk::wav(&pcm).ok()?;
    (wav.len() > 44 && wav.len() <= MAX_WAV).then_some(wav)
}

/// Demo-only synthetic chime; no captured speech or account data.
pub(crate) fn demo_silk() -> Option<&'static [u8]> {
    static SAMPLE: OnceLock<Option<Vec<u8>>> = OnceLock::new();
    SAMPLE
        .get_or_init(|| {
            let count = (DEMO_DURATION * silk::SAMPLE_RATE / 1000) as usize;
            let pcm = (0..count)
                .map(|i| {
                    let t = i as f64 / silk::SAMPLE_RATE as f64;
                    let f = if t < 0.4 { 440.0 } else { 550.0 };
                    let pulse = (std::f64::consts::PI * (t % 0.4) / 0.4).sin();
                    (6500.0 * pulse * (t * f * std::f64::consts::TAU).sin()) as i16
                })
                .collect::<Vec<_>>();
            silk::encode(&pcm).ok()
        })
        .as_deref()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn microphone_pcm_roundtrips_through_upstream_silk() {
        let demo = demo_silk().unwrap();
        let wav = to_wav(demo).unwrap();
        assert!(wav.starts_with(b"RIFF"));
        assert_eq!(u32::from_le_bytes(wav[24..28].try_into().unwrap()), 16_000);
        let (wire, ms) = encode(&wav[44..]).unwrap();
        assert_eq!(ms, DEMO_DURATION);
        assert_eq!(silk::validate_framing(&wire).unwrap(), DEMO_DURATION);
        assert!(encode(&[0; 24]).is_none());
        assert!(to_wav(b"not-an-audio-note").is_none());
    }

    #[test]
    fn long_voice_decodes_through_the_existing_silk_path() {
        let segment = demo_silk().unwrap();
        let mut long = segment[..10].to_vec();
        for _ in 0..91 {
            long.extend_from_slice(&segment[10..]);
        }
        let duration_ms = 91 * DEMO_DURATION;
        let wav = to_wav(&long).expect("decoded SILK voice longer than 60 seconds");
        let bytes = (duration_ms * silk::SAMPLE_RATE / 1000 * 2) as usize;
        assert_eq!(wav.len(), 44 + bytes);
        assert!(
            encode(&wav[44..]).is_none(),
            "transport still takes one note at a time"
        );
        let body = format!(
            "<msg><voicemsg length='{}' voicelength='{}' endflag='1'/></msg>",
            1024 * 1024 + 1,
            duration_ms
        );
        let raw = crate::fixture_message_kind("peer", "self", &body, 61, 1, 34);
        let offer = offered(&raw, "self", "peer", "61").unwrap();
        assert_eq!(offer.length, Some(1024 * 1024 + 1));
        assert_eq!(offer.duration_ms, Some(duration_ms));
    }

    #[test]
    fn only_a_final_scoped_voice_offer_can_fetch() {
        let body = "<msg><voicemsg length='32' endflag='1' voicelength='500' voiceurl='opaque-id' aeskey='01010101010101010101010101010101'/></msg>";
        let raw = crate::fixture_message_kind("peer", "self", body, 61, 1, 34);
        let note = offered(&raw, "self", "peer", "61").unwrap();
        assert_eq!(note.duration_ms, Some(500));
        assert_eq!(note.cdn.unwrap().file_id, "opaque-id");
        assert!(offered(&raw, "other", "peer", "61").is_none());
        assert!(offered(&raw, "self", "other", "61").is_none());
        assert!(offered(&raw, "self", "peer", "62").is_none());
        let early = crate::fixture_message_kind(
            "peer",
            "self",
            &body.replace("endflag='1'", "endflag='0'"),
            61,
            1,
            34,
        );
        assert!(offered(&early, "self", "peer", "61").is_none());
        let pending = project(&wire::decode_add_message(&early, "self").unwrap(), "self").unwrap();
        assert_eq!(pending, (json!({"streamState":"pending"}), true));
        let cancelled = crate::fixture_message_kind(
            "peer",
            "self",
            &body.replace("<voicemsg", "<voicemsg cancelflag='1'"),
            61,
            1,
            34,
        );
        assert!(offered(&cancelled, "self", "peer", "61").is_none());
        assert_eq!(
            project(
                &wire::decode_add_message(&cancelled, "self").unwrap(),
                "self"
            ),
            Some((json!({"streamState":"cancelled"}), true))
        );
    }
}

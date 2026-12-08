//! Message-bound image offers and bounded mobile still previews. The original
//! authenticated packet is opaque to the UI and stored only in the protected
//! account inbox. CDN data is requested by the existing approved transport.

use crate::attachments::DownloadPlan;
use base64::{engine::general_purpose::STANDARD, Engine};
use image::{
    codecs::{gif::GifDecoder, jpeg::JpegEncoder, png::PngEncoder, webp::WebPDecoder},
    metadata::LoopCount,
    AnimationDecoder, DynamicImage, Frames, ImageDecoder, ImageEncoder, ImageFormat, ImageReader,
    Limits, Rgb, RgbImage, RgbaImage,
};
use roxmltree::{Document, Node, ParsingOptions};
use serde::Deserialize;
use serde_json::{json, Value};
use std::io::Cursor;
use wechat_protocol::{
    media::{
        validate_tp_auth_key, validate_tp_media_url, DownloadReceipt, DownloadedMedia,
        MediaDescriptor, MediaQuality, PreparedImageUpload, TpMediaDescriptor,
        MAX_CDN_TRANSFER_BYTES,
    },
    wire::{self, AddMessage},
};

pub(crate) const MAX_PACKET: usize = 24 * 1024;
pub(crate) const MAX_SOURCE: usize = 12 * 1024 * 1024;
pub(crate) const MAX_UPLOAD_JPEG: usize = 4 * 1024 * 1024;
const MAX_PREVIEW: usize = 1024 * 1024;
const MAX_MOTION_FRAMES: u32 = 120;
const MAX_MOTION_PIXELS: u64 = 6_000_000;

pub(crate) enum Preview {
    Still {
        bytes: Vec<u8>,
        limited: bool,
    },
    Motion {
        frames: Vec<MotionFrame>,
        cycles: Option<u32>,
    },
}

pub(crate) struct MotionFrame {
    bytes: Vec<u8>,
    milliseconds: u32,
}

impl Preview {
    pub(crate) fn into_reply(self) -> Value {
        match self {
            Self::Still { bytes, limited } => json!({
                "kind":"image", "imagePreview":STANDARD.encode(bytes), "previewLimited":limited
            }),
            Self::Motion { frames, cycles } => json!({
                "kind":"image", "pictureMotion":{
                    "frames":frames.into_iter().map(|frame| json!({
                        "image":STANDARD.encode(frame.bytes), "milliseconds":frame.milliseconds
                    })).collect::<Vec<_>>(),
                    "cycles":cycles
                }
            }),
        }
    }
}

#[derive(Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Variant {
    Standard,
    Thumbnail,
    Original,
    VideoPoster,
}

impl Variant {
    fn name(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Thumbnail => "thumbnail",
            Self::Original => "original",
            Self::VideoPoster => "video_poster",
        }
    }

    fn fields(self) -> (&'static str, &'static str, &'static str, MediaQuality) {
        match self {
            Self::Standard => ("cdnmidimgurl", "aeskey", "length", MediaQuality::Standard),
            Self::Thumbnail | Self::VideoPoster => (
                "cdnthumburl",
                "cdnthumbaeskey",
                "cdnthumblength",
                MediaQuality::Thumbnail,
            ),
            Self::Original => ("cdnbigimgurl", "aeskey", "hdlength", MediaQuality::Original),
        }
    }

    fn enterprise_fields(self) -> (&'static str, &'static str, &'static str) {
        match self {
            Self::Standard => ("tpurl", "aeskey", "tplength"),
            Self::Thumbnail | Self::VideoPoster => ("tpthumburl", "tpthumbaeskey", "tpthumblength"),
            Self::Original => ("tphdurl", "aeskey", "tphdlength"),
        }
    }
}

fn child<'a, 'i>(node: Node<'a, 'i>, name: &str) -> Option<Node<'a, 'i>> {
    let mut found = node
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == name);
    let first = found.next()?;
    (found.next().is_none() && first.tag_name().namespace().is_none()).then_some(first)
}

fn from_xml(text: &str) -> Option<Document<'_>> {
    if text.len() > MAX_PACKET {
        return None;
    }
    Document::parse_with_options(
        text,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 96,
            ..Default::default()
        },
    )
    .ok()
}

fn image_xml<'a>(message: &'a AddMessage, account: &str) -> Option<Document<'a>> {
    if message.message_type != 3 || (message.from != account && message.to != account) {
        return None;
    }
    let plain = message.content_text.as_deref()?;
    if let Some(parsed) = from_xml(plain) {
        return Some(parsed);
    }
    let sender = crate::message_projection::group_sender(message, account)?;
    let text = plain.strip_prefix(sender)?.strip_prefix(":\n")?;
    from_xml(text)
}

fn num(value: &str) -> Option<u64> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let number = value.parse::<u64>().ok()?;
    (number > 0).then_some(number)
}

fn aes(value: &str) -> Option<Vec<u8>> {
    if value.len() != 32 || !value.bytes().all(|b| b.is_ascii_hexdigit()) {
        return None;
    }
    (0..32)
        .step_by(2)
        .map(|i| u8::from_str_radix(&value[i..i + 2], 16).ok())
        .collect()
}

fn plan(img: Node<'_, '_>, variant: Variant) -> Option<DownloadPlan> {
    let (file, key, size, quality) = variant.fields();
    let limit = if variant == Variant::Original {
        MAX_CDN_TRANSFER_BYTES
    } else {
        MAX_SOURCE
    };
    let length = |field| {
        img.attribute(field)
            .map(|value| num(value).filter(|&n| n <= limit as u64).ok_or(()))
            .transpose()
            .ok()
    };
    let expiry = img
        .attribute("expiretime")
        .or_else(|| img.attribute("expire"))
        .map(|s| num(s).ok_or(()))
        .transpose()
        .ok()?;
    let expected_md5 = if variant == Variant::Original {
        let hash = img.attribute("md5").filter(|s| !s.is_empty());
        if hash.is_some_and(|s| s.len() != 32 || !s.bytes().all(|b| b.is_ascii_hexdigit())) {
            return None;
        }
        hash.map(str::to_owned)
    } else {
        None
    };
    let strict_size = variant == Variant::Original;
    if let Some(id) = img.attribute(file).filter(|value| !value.is_empty()) {
        if id.len() > 8192
            || !id.is_ascii()
            || id
                .bytes()
                .any(|b| b.is_ascii_control() || b.is_ascii_whitespace())
            || id.contains("://")
        {
            return None;
        }
        return Some(DownloadPlan::Cdn(MediaDescriptor {
            file_id: id.into(),
            aes_key: aes(img.attribute(key)?)?,
            quality,
            expected_bytes: length(size)?,
            expected_md5,
            strict_size,
            expires_at: expiry,
        }));
    }
    let (url, key, size) = variant.enterprise_fields();
    let url = img.attribute(url)?;
    let auth = img.attribute("tpauthkey")?;
    validate_tp_media_url(url).ok()?;
    validate_tp_auth_key(auth).ok()?;
    let key = img.attribute(key).filter(|s| !s.is_empty()).or_else(|| {
        (variant == Variant::Thumbnail)
            .then(|| img.attribute("aeskey"))
            .flatten()
    })?;
    Some(DownloadPlan::Tp(TpMediaDescriptor {
        url: url.into(),
        auth_key: auth.into(),
        aes_key: aes(key)?,
        quality,
        expected_bytes: length(size)?,
        expected_md5,
        strict_size,
        expires_at: expiry,
    }))
}

fn image_node<'a, 'i>(doc: &'a Document<'i>) -> Option<Node<'a, 'i>> {
    let root = doc.root_element();
    if root.tag_name().name() != "msg" || root.tag_name().namespace().is_some() {
        return None;
    }
    child(root, "img")
}

pub(crate) fn offer(message: &AddMessage, account: &str) -> Option<Value> {
    if message.raw.len() > MAX_PACKET {
        return None;
    }
    let doc = image_xml(message, account)?;
    offer_from_doc(&message.raw, &doc)
}

pub(crate) fn group_info(
    message: &AddMessage,
    account: &str,
) -> Option<crate::message_projection::MediaGroupInfo> {
    if message.raw.len() > MAX_PACKET {
        return None;
    }
    let doc = image_xml(message, account)?;
    crate::message_projection::media_group_from_doc(&doc)
}

pub(crate) fn embedded_offer(packet: &[u8], content: &str) -> Option<Value> {
    if packet.is_empty() || packet.len() > MAX_PACKET {
        return None;
    }
    offer_from_doc(packet, &from_xml(content)?)
}

fn offer_from_doc(packet: &[u8], doc: &Document<'_>) -> Option<Value> {
    let img = image_node(doc)?;
    let variants: Vec<_> = [Variant::Standard, Variant::Thumbnail, Variant::Original]
        .into_iter()
        .filter(|&v| plan(img, v).is_some())
        .map(Variant::name)
        .collect();
    if variants.is_empty() {
        return None;
    }
    Some(json!({"variants":variants,"protectedPacket":STANDARD.encode(packet)}))
}

pub(crate) fn plan_for(
    payload: &[u8],
    account: &str,
    thread: &str,
    id: &str,
    variant: Variant,
) -> Option<DownloadPlan> {
    if variant == Variant::VideoPoster {
        return crate::videos::poster_for(payload, account, thread, id);
    }
    if payload.len() > MAX_PACKET {
        return None;
    }
    let msg = wire::decode_add_message(payload, account).ok()?;
    if msg.peer != thread || msg.server_message_id.as_deref() != Some(id) {
        return None;
    }
    if msg.message_type == 49 {
        if variant == Variant::Thumbnail {
            if let Some(thumb) = crate::stickers::thumbnail_for(payload, account, thread, id) {
                return Some(DownloadPlan::Cdn(thumb));
            }
        }
        let content = crate::message_projection::quoted_media_content(&msg, account, 3)?;
        plan(image_node(&from_xml(&content)?)?, variant)
    } else {
        let doc = image_xml(&msg, account)?;
        plan(image_node(&doc)?, variant)
    }
}

pub(crate) fn original_plan(
    payload: &[u8],
    account: &str,
    thread: &str,
    id: &str,
) -> Option<DownloadPlan> {
    plan_for(payload, account, thread, id, Variant::Original)
}

pub(crate) fn preview_reservation(plan: &DownloadPlan, variant: Variant) -> Option<u64> {
    match plan.expected_bytes() {
        Some(size) if (1..=MAX_SOURCE as u64).contains(&size) => Some(size),
        None if matches!(variant, Variant::Thumbnail | Variant::VideoPoster) => Some(512 * 1024),
        _ => None,
    }
}

fn copy_info(plan: &DownloadPlan) -> (MediaQuality, Option<&str>) {
    match plan {
        DownloadPlan::Cdn(desc) => (desc.quality, desc.expected_md5.as_deref()),
        DownloadPlan::Tp(desc) => (desc.quality, desc.expected_md5.as_deref()),
    }
}

fn matches_copy(receipt: &DownloadReceipt, plan: &DownloadPlan) -> bool {
    let (quality, md5) = copy_info(plan);
    receipt.requested_quality == quality
        && receipt
            .substituted_filetype
            .is_none_or(|kind| kind == quality.filetype())
        && md5.is_none_or(|hash| hash.eq_ignore_ascii_case(&receipt.md5))
}

pub(crate) fn verifies_forward_standard(receipt: &DownloadReceipt, plan: &DownloadPlan) -> bool {
    receipt.requested_quality == MediaQuality::Standard
        && matches_copy(receipt, plan)
        && match plan.expected_bytes() {
            Some(n) => receipt.advertised_size_matches == Some(true) && n == receipt.byte_length,
            None => receipt.advertised_size_matches.is_none(),
        }
        && (1..=MAX_SOURCE as u64).contains(&receipt.byte_length)
        && crate::file_send::digest_shape(&receipt.sha256)
}

pub(crate) fn verifies_original(receipt: &DownloadReceipt, plan: &DownloadPlan) -> bool {
    receipt.requested_quality == MediaQuality::Original
        && matches_copy(receipt, plan)
        && match plan.expected_bytes() {
            Some(exact) => {
                receipt.advertised_size_matches == Some(true) && receipt.byte_length == exact
            }
            None => receipt.advertised_size_matches.is_none(),
        }
        && (1..=MAX_CDN_TRANSFER_BYTES as u64).contains(&receipt.byte_length)
        && crate::file_send::digest_shape(&receipt.sha256)
}

// Used only for receipts returned by the digest-required CDN derivative route.
pub(crate) fn verifies_transcoded(receipt: &DownloadReceipt) -> bool {
    receipt.requested_quality == MediaQuality::Original
        && receipt.picture_format == Some(1)
        && receipt.substituted_filetype == Some(1)
        && (1..=MAX_CDN_TRANSFER_BYTES as u64).contains(&receipt.byte_length)
        && crate::file_send::digest_shape(&receipt.sha256)
}

pub(crate) fn saved_format(bytes: &[u8]) -> anyhow::Result<&'static str> {
    if bytes.starts_with(b"wxgf") {
        wechat_ext_compat::wxgf_ext::validate_wxgf_container(bytes)?;
        return Ok("wxgf");
    }
    match wechat_ext_compat::still_image::inspect_still_image(bytes)?
        .content_type
        .as_str()
    {
        "image/jpeg" => Ok("jpg"),
        "image/png" => Ok("png"),
        "image/webp" => Ok("webp"),
        "image/gif" => Ok("gif"),
        _ => anyhow::bail!("Unsupported original picture format"),
    }
}

#[cfg(test)]
pub(crate) fn verify_download(
    fetched: DownloadedMedia,
    plan: &DownloadPlan,
    variant: Variant,
) -> Option<Preview> {
    verified_preview(fetched, plan, variant).ok()
}

pub(crate) fn verified_preview(
    fetched: DownloadedMedia,
    plan: &DownloadPlan,
    variant: Variant,
) -> Result<Preview, crate::native_session::SessionError> {
    use crate::native_session::SessionError;
    let (bytes, receipt) = fetched.into_parts();
    if !matches_copy(&receipt, plan)
        || (variant == Variant::Original && receipt.advertised_size_matches == Some(false))
    {
        return Err(SessionError::MediaIntegrity);
    }
    if variant == Variant::VideoPoster {
        return Ok(Preview::Still {
            bytes: first_preview(&bytes).ok_or(SessionError::MediaFormat)?,
            limited: false,
        });
    }
    if matches!(
        image::guess_format(&bytes),
        Ok(ImageFormat::Gif | ImageFormat::WebP)
    ) {
        return motion_preview(&bytes).ok_or(SessionError::MediaFormat);
    }
    Ok(Preview::Still {
        bytes: preview(&bytes).ok_or(SessionError::MediaFormat)?,
        limited: false,
    })
}

fn motion_preview(bytes: &[u8]) -> Option<Preview> {
    motion_preview_with_limit(bytes, MAX_MOTION_FRAMES)
}

fn motion_preview_with_limit(bytes: &[u8], max_frames: u32) -> Option<Preview> {
    if bytes.len() > MAX_SOURCE {
        return None;
    }
    // The shared full-container check rejects incomplete GIF, corrupted RIFF,
    // oversized canvas/frame budgets and malformed later frames.
    let info = wechat_ext_compat::still_image::inspect_still_image(bytes).ok()?;
    let mut limits = Limits::default();
    limits.max_image_width = Some(4096);
    limits.max_image_height = Some(4096);
    limits.max_alloc = Some(64 * 1024 * 1024);
    match info.content_type.as_str() {
        "image/gif" => {
            let mut decoder = GifDecoder::new(Cursor::new(bytes)).ok()?;
            decoder.set_limits(limits).ok()?;
            let cycles = decoder.loop_count();
            present_frames(decoder.into_frames(), info.frames, cycles, max_frames)
        }
        "image/webp" => {
            // The protocol can retain trailing storage bytes, but never feed
            // those bytes to the second, presentation-only decode.
            let span = usize::try_from(u32::from_le_bytes(bytes.get(4..8)?.try_into().ok()?))
                .ok()?
                .checked_add(8)?;
            let mut decoder = WebPDecoder::new(Cursor::new(bytes.get(..span)?)).ok()?;
            if decoder.has_animation() {
                decoder.set_limits(limits).ok()?;
                let cycles = decoder.loop_count();
                present_frames(decoder.into_frames(), info.frames, cycles, max_frames)
            } else {
                let mut still_limits = Limits::default();
                still_limits.max_image_width = Some(32768);
                still_limits.max_image_height = Some(32768);
                still_limits.max_alloc = Some(128 * 1024 * 1024);
                decoder.set_limits(still_limits).ok()?;
                let orientation = decoder.orientation().ok()?;
                let mut image = DynamicImage::from_decoder(decoder).ok()?;
                image.apply_orientation(orientation);
                if image.color().has_alpha() {
                    first_frame(&image.into_rgba8(), false)
                } else {
                    encode_preview(&image).map(|bytes| Preview::Still {
                        bytes,
                        limited: false,
                    })
                }
            }
        }
        _ => None,
    }
}

fn present_frames(
    mut source: Frames<'_>,
    count: u32,
    cycles: LoopCount,
    max_frames: u32,
) -> Option<Preview> {
    let first = source.next()?.ok()?;
    let (width, height) = first.buffer().dimensions();
    if width == 0 || height == 0 || count == 0 {
        return None;
    }
    if count == 1 || count > max_frames {
        return first_frame(first.buffer(), count > 1);
    }
    // Uniform dimensions so playback and pinch zoom never jump between
    // frames. Bound simultaneously held raster memory on a phone.
    let mut edge = width.max(height).min(640);
    while u64::from(edge) * u64::from(edge) * u64::from(count) > MAX_MOTION_PIXELS {
        edge = edge * 3 / 4;
    }
    let mut frames = Vec::with_capacity(count as usize);
    for frame in std::iter::once(Ok(first)).chain(source) {
        let frame = frame.ok()?;
        if frame.buffer().dimensions() != (width, height) || frames.len() >= count as usize {
            return None;
        }
        let (numerator, denominator) = frame.delay().numer_denom_ms();
        // Timer resolution and malformed zero delays must not cause a spin.
        let interval = numerator.checked_div(denominator)?.max(20);
        frames.push((thumb(frame.buffer(), edge), interval));
    }
    if frames.len() != count as usize {
        return None;
    }
    let cycles = match cycles {
        LoopCount::Infinite => None,
        LoopCount::Finite(count) => Some(count.get()),
    };
    for limit in [edge, edge.min(320), edge.min(160), edge.min(80)] {
        if let Some(frames) = encode_motion(&frames, limit) {
            return Some(Preview::Motion { frames, cycles });
        }
    }
    first_frame(&frames.first()?.0, true)
}

fn thumb(source: &RgbaImage, edge: u32) -> RgbaImage {
    let longest = source.width().max(source.height());
    if longest <= edge {
        return source.clone();
    }
    let scale = |side: u32| (side * edge / longest).max(1);
    image::imageops::thumbnail(source, scale(source.width()), scale(source.height()))
}

fn encode_motion(frames: &[(RgbaImage, u32)], edge: u32) -> Option<Vec<MotionFrame>> {
    let mut remaining = MAX_PREVIEW;
    let mut result = Vec::with_capacity(frames.len());
    for (full, milliseconds) in frames {
        let scaled = (full.width().max(full.height()) > edge).then(|| thumb(full, edge));
        let bytes = encode_frame(scaled.as_ref().unwrap_or(full))?;
        remaining = remaining.checked_sub(bytes.len())?;
        result.push(MotionFrame {
            bytes,
            milliseconds: *milliseconds,
        });
    }
    Some(result)
}

fn first_frame(image: &RgbaImage, limited: bool) -> Option<Preview> {
    for edge in [1024, 640, 320] {
        let bytes = encode_frame(&thumb(image, edge))?;
        if bytes.len() <= MAX_PREVIEW {
            return Some(Preview::Still { bytes, limited });
        }
    }
    None
}

fn encode_frame(image: &RgbaImage) -> Option<Vec<u8>> {
    let mut bytes = Vec::new();
    if image.pixels().any(|pixel| pixel[3] != 255) {
        PngEncoder::new(&mut bytes)
            .write_image(
                image.as_raw(),
                image.width(),
                image.height(),
                image::ExtendedColorType::Rgba8,
            )
            .ok()?;
    } else {
        let rgb = RgbImage::from_fn(image.width(), image.height(), |x, y| {
            let [r, g, b, _] = image.get_pixel(x, y).0;
            Rgb([r, g, b])
        });
        JpegEncoder::new_with_quality(&mut bytes, 80)
            .encode_image(&rgb)
            .ok()?;
    }
    Some(bytes)
}

/// Normalize animated previews to a still without handing original
/// animation bytes to the thumbnail consumer.
pub(crate) fn first_preview(input: &[u8]) -> Option<Vec<u8>> {
    match image::guess_format(input) {
        Ok(ImageFormat::Gif | ImageFormat::WebP) => match motion_preview_with_limit(input, 1)? {
            Preview::Still { bytes, .. } => Some(bytes),
            Preview::Motion { frames, .. } => frames.into_iter().next().map(|frame| frame.bytes),
        },
        _ => preview(input),
    }
}

fn preview(input: &[u8]) -> Option<Vec<u8>> {
    if input.starts_with(b"wxgf") {
        #[cfg(any(target_os = "ios", all(target_os = "macos", test)))]
        return encode_preview(&decode_wxgf(input)?);
        #[cfg(not(any(target_os = "ios", all(target_os = "macos", test))))]
        return None;
    }
    encode_preview(&decode_still(input)?)
}

#[cfg(any(target_os = "ios", all(target_os = "macos", test)))]
pub(crate) fn decode_wxgf(input: &[u8]) -> Option<DynamicImage> {
    unsafe extern "C" {
        fn xm_decode_wxgf_still(
            sets: *const *const u8,
            sizes: *const usize,
            set_count: usize,
            sample: *const u8,
            sample_size: usize,
            width: u32,
            height: u32,
            rgb: *mut u8,
            capacity: usize,
            out_width: *mut u32,
            out_height: *mut u32,
        ) -> i32;
    }
    if input.len() > MAX_SOURCE {
        return None;
    }
    let still = wechat_ext_compat::wxgf_ext::wxgf_hevc_still(input).ok()?;
    let mut sample = zeroize::Zeroizing::new(Vec::new());
    for nal in &still.slices {
        let len = u32::try_from(nal.len()).ok()?;
        sample.extend_from_slice(&len.to_be_bytes());
        sample.extend_from_slice(nal);
    }
    let sets: Vec<_> = still
        .parameter_sets
        .iter()
        .map(|nal| nal.as_ptr())
        .collect();
    let sizes: Vec<_> = still.parameter_sets.iter().map(|nal| nal.len()).collect();
    let longest = still.width.max(still.height);
    let shortest = still.width.min(still.height).max(1);
    let (max_long, max_short) = if longest > shortest * 2 {
        (4096u32, 1440u32)
    } else {
        (1440u32, 1440u32)
    };
    let mut scale = ((max_long as f64) / (longest as f64))
        .min((max_short as f64) / (shortest as f64))
        .min(1.0);
    let est_pixels = (still.width as f64 * scale) * (still.height as f64 * scale);
    if est_pixels > 4_500_000.0 {
        scale *= (4_500_000.0 / est_pixels).sqrt();
    }
    let possible_width = ((still.width as f64 * scale).ceil() as u32)
        .max(1)
        .min(max_long);
    let possible_height = ((still.height as f64 * scale).ceil() as u32)
        .max(1)
        .min(max_long);
    let mut rgb = vec![0; (possible_width * possible_height * 3) as usize];
    let (mut width, mut height) = (0, 0);
    // The checked parameter sets borrow input and the sized sample and RGB
    // buffers stay alive until VideoToolbox drains and invalidates its session.
    let result = unsafe {
        xm_decode_wxgf_still(
            sets.as_ptr(),
            sizes.as_ptr(),
            sets.len(),
            sample.as_ptr(),
            sample.len(),
            still.width,
            still.height,
            rgb.as_mut_ptr(),
            rgb.len(),
            &mut width,
            &mut height,
        )
    };
    if result != 1
        || !(1..=possible_width).contains(&width)
        || !(1..=possible_height).contains(&height)
    {
        return None;
    }
    rgb.truncate((width * height * 3) as usize);
    RgbImage::from_raw(width, height, rgb).map(DynamicImage::ImageRgb8)
}

pub(crate) fn avatar_thumbnail(input: &[u8]) -> Option<Vec<u8>> {
    if input.len() > crate::avatars::MAX_SOURCE {
        return None;
    }
    let info = wechat_ext_compat::still_image::inspect_still_image(input).ok()?;
    if !(1..=2048).contains(&info.width) || !(1..=2048).contains(&info.height) || info.frames != 1 {
        return None;
    }
    let bytes = encode_jpeg(&decode_still(input)?, 256, 82)?;
    (bytes.len() <= crate::avatars::MAX_PREVIEW).then_some(bytes)
}

pub(crate) fn valid_channels_cover_source(input: &[u8]) -> bool {
    if input.is_empty() || input.len() > crate::channels_playback::MAX_COVER_SOURCE {
        return false;
    }
    let Ok(format @ (ImageFormat::Jpeg | ImageFormat::Png)) = image::guess_format(input) else {
        return false;
    };
    ImageReader::with_format(Cursor::new(input), format)
        .into_dimensions()
        .is_ok_and(|(w, h)| (1..=2048).contains(&w) && (1..=2048).contains(&h))
}

pub(crate) fn channels_cover_thumbnail(input: &[u8]) -> Option<Vec<u8>> {
    if !valid_channels_cover_source(input) {
        return None;
    }
    let image = decode_still(input)?;
    [(512, 82), (384, 75)]
        .into_iter()
        .find_map(|(edge, quality)| {
            let bytes = encode_jpeg(&image, edge, quality)?;
            (bytes.len() <= crate::channels_playback::MAX_COVER).then_some(bytes)
        })
}

fn decode_still(input: &[u8]) -> Option<DynamicImage> {
    if input.is_empty() || input.len() > MAX_SOURCE {
        return None;
    }
    let format = image::guess_format(input).ok()?;
    if !matches!(format, ImageFormat::Jpeg | ImageFormat::Png) {
        return None;
    }
    let (width, height) = ImageReader::with_format(Cursor::new(input), format)
        .into_dimensions()
        .ok()?;
    let max_pixels = if format == ImageFormat::Jpeg {
        64_000_000
    } else {
        32_000_000
    };
    if width == 0
        || height == 0
        || width > 32768
        || height > 32768
        || u64::from(width) * u64::from(height) > max_pixels
    {
        return None;
    }
    // The shared inspector checks the actual framing, including JPEG/PNG end markers.
    let inspected = wechat_ext_compat::still_image::inspect_still_image(input).ok()?;
    if inspected.frames != 1 || inspected.width != width || inspected.height != height {
        return None;
    }
    let mut limits = Limits::default();
    limits.max_image_width = Some(32768);
    limits.max_image_height = Some(32768);
    limits.max_alloc = Some(256 * 1024 * 1024);
    let mut reader = ImageReader::with_format(Cursor::new(input), format);
    reader.limits(limits);
    let mut decoder = reader.into_decoder().ok()?;
    let orientation = decoder.orientation().ok()?;
    let mut pixels = DynamicImage::from_decoder(decoder).ok()?;
    pixels.apply_orientation(orientation);
    Some(pixels)
}

/// Build independent, metadata-free JPEG copies using mobile bounds, then
/// pass them to the upstream image upload preparer unchanged.
pub(crate) fn prepare_upload(input: &[u8], recipient: &str) -> Option<PreparedImageUpload> {
    if input.len() > MAX_UPLOAD_JPEG || !input.starts_with(&[0xff, 0xd8, 0xff]) {
        return None;
    }
    let pixels = decode_still(input)?;
    let original = encode_jpeg(&pixels, 2400, 89)?;
    if original.len() > MAX_UPLOAD_JPEG {
        return None;
    }
    prepare_copies(&original, &pixels, recipient)
}

pub(crate) fn prepare_original_upload(
    original: &[u8],
    display: &[u8],
    recipient: &str,
) -> Option<PreparedImageUpload> {
    if display.len() > MAX_UPLOAD_JPEG || !display.starts_with(&[0xff, 0xd8, 0xff]) {
        return None;
    }
    prepare_copies(original, &decode_still(display)?, recipient)
}

fn prepare_copies(
    original: &[u8],
    pixels: &DynamicImage,
    recipient: &str,
) -> Option<PreparedImageUpload> {
    let standard = small_jpeg(
        pixels,
        &[(1280, 83), (960, 75), (704, 65), (480, 50), (320, 45)],
    )?;
    let thumbnail = small_jpeg(pixels, &[(256, 76), (192, 65), (128, 55)])?;
    PreparedImageUpload::prepare(original, &standard, &thumbnail, "photo.jpg", recipient).ok()
}

fn small_jpeg(pixels: &DynamicImage, attempts: &[(u32, u8)]) -> Option<Vec<u8>> {
    for &(edge, quality) in attempts {
        let jpeg = encode_jpeg(pixels, edge, quality)?;
        if jpeg.len() <= 65_520 {
            return Some(jpeg);
        }
    }
    None
}

fn encode_jpeg(image: &DynamicImage, edge: u32, quality: u8) -> Option<Vec<u8>> {
    let resized = if image.width() <= edge && image.height() <= edge {
        image.to_rgb8()
    } else {
        image.thumbnail(edge, edge).to_rgb8()
    };
    let mut bytes = Vec::new();
    JpegEncoder::new_with_quality(&mut bytes, quality)
        .encode_image(&resized)
        .ok()?;
    Some(bytes)
}

fn encode_preview(image: &DynamicImage) -> Option<Vec<u8>> {
    let w = image.width();
    let h = image.height();
    let longest = w.max(h);
    let shortest = w.min(h).max(1);
    if longest > shortest.saturating_mul(2) {
        for (max_short, max_long, max_pixels, quality) in [
            (1080u32, 8192u32, 4_500_000.0f64, 80u8),
            (900, 6144, 3_500_000.0, 72),
            (720, 4096, 2_500_000.0, 64),
            (540, 3072, 1_500_000.0, 55),
            (360, 2048, 900_000.0, 50),
        ] {
            let mut scale = ((max_short as f64) / (shortest as f64))
                .min((max_long as f64) / (longest as f64))
                .min(1.0);
            let pixels = (w as f64 * scale) * (h as f64 * scale);
            if pixels > max_pixels {
                scale *= (max_pixels / pixels).sqrt();
            }
            let target_edge = ((longest as f64 * scale).floor() as u32).max(1);
            let bytes = encode_jpeg(image, target_edge, quality)?;
            if bytes.len() <= MAX_PREVIEW {
                return Some(bytes);
            }
        }
        return None;
    }
    for (edge, quality) in [(1440, 83), (900, 75), (720, 65)] {
        let bytes = encode_jpeg(image, edge, quality)?;
        if bytes.len() <= MAX_PREVIEW {
            return Some(bytes);
        }
    }
    None
}

pub(crate) fn fixture_preview() -> Option<Vec<u8>> {
    let size = (480, 300);
    let pixels = RgbImage::from_fn(size.0, size.1, |x, y| {
        let ridge = 138_i32 + (i32::try_from(x).unwrap_or(0) - 230).abs() / 5;
        if y as i32 > ridge {
            Rgb([45, (110 + y / 4) as u8, 100])
        } else if (x as i32 - 362).pow(2) + (y as i32 - 69).pow(2) < 37 * 37 {
            Rgb([255, 207, 132])
        } else {
            Rgb([170 + (y / 5) as u8, 197 + (y / 8) as u8, 222])
        }
    });
    encode_preview(&DynamicImage::ImageRgb8(pixels))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn outgoing_picture_produces_independent_bounded_copies() {
        let jpeg = fixture_preview().unwrap();
        let prepared = prepare_upload(&jpeg, "peer").expect("protocol accepts mobile copies");
        assert_eq!((prepared.width, prepared.height), (480, 300));
        assert_eq!(
            (prepared.standard.width, prepared.standard.height),
            (480, 300)
        );
        assert_eq!(prepared.thumbnail.width, 256);
        assert!(prepared.thumbnail.height < prepared.standard.height);
        assert_ne!(prepared.original.md5, prepared.standard.md5);
        assert_ne!(prepared.standard.md5, prepared.thumbnail.md5);
        assert!(prepare_upload(&jpeg[..jpeg.len() - 2], "peer").is_none());
        assert!(prepare_upload(&vec![0xff; MAX_UPLOAD_JPEG + 1], "peer").is_none());
    }

    #[test]
    fn original_picture_retains_exact_jpeg_and_fits_independent_previews() {
        use sha2::{Digest, Sha256};
        let mut seed = 0x2f471517u32;
        let noisy = RgbImage::from_fn(1280, 850, |_, _| {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            Rgb([(seed >> 24) as u8, (seed >> 16) as u8, (seed >> 8) as u8])
        });
        let pixels = DynamicImage::ImageRgb8(noisy);
        let display = encode_jpeg(&pixels, 1280, 90).unwrap();
        let mut original = display.clone();
        original.splice(2..2, [0xff, 0xfe, 0, 7, b'p', b'h', b'o', b't', b'o']);
        let result = prepare_original_upload(&original, &display, "peer").unwrap();
        assert_eq!((result.width, result.height), (1280, 850));
        assert_eq!(result.original.plaintext_bytes as usize, original.len());
        assert_eq!(
            result.original.sha256,
            format!("{:x}", Sha256::digest(&original))
        );
        assert!(result.standard.width < 1280);
        assert!(result.standard.plaintext_bytes <= 65_520);
        assert!(result.thumbnail.plaintext_bytes <= 65_520);
        assert_ne!(result.original.sha256, result.standard.sha256);
        assert_ne!(result.standard.sha256, result.thumbnail.sha256);
        assert!(
            prepare_original_upload(&original[..original.len() - 2], &display, "peer").is_none()
        );
    }

    #[test]
    fn advertised_image_requires_exact_thread_and_message_key() {
        let xml = "<msg><img cdnmidimgurl=\"opaque-image-id\" aeskey=\"000102030405060708090a0b0c0d0e0f\" length=\"1200\"/></msg>";
        let raw = crate::fixture_message_kind("peer", "self", xml, 17, 50, 3);
        let msg = wire::decode_add_message(&raw, "self").unwrap();
        assert_eq!(
            offer(&msg, "self").unwrap()["variants"],
            json!(["standard"])
        );
        assert!(plan_for(&raw, "self", "peer", "17", Variant::Standard).is_some());
        for (thread, id) in [("other", "17"), ("peer", "18")] {
            assert!(plan_for(&raw, "self", thread, id, Variant::Standard).is_none());
        }
        assert!(plan_for(&raw, "self", "peer", "17", Variant::Original).is_none());
    }

    #[test]
    fn rejects_unbound_metadata_and_truncated_or_mislabeled_payloads() {
        let xml = "<msg><img cdnmidimgurl=\"https://bad.invalid/p\" aeskey=\"000102030405060708090a0b0c0d0e0f\"/></msg>";
        let raw = crate::fixture_message_kind("peer", "self", xml, 17, 50, 3);
        assert!(plan_for(&raw, "self", "peer", "17", Variant::Standard).is_none());
        let test = fixture_preview().unwrap();
        assert!(preview(&test).is_some());
        assert!(preview(&test[..test.len() - 2]).is_none());
        let descriptor = MediaDescriptor {
            file_id: "opaque".into(),
            aes_key: vec![0; 16],
            quality: MediaQuality::Standard,
            expected_bytes: None,
            expected_md5: None,
            strict_size: false,
            expires_at: None,
        };
        let actual = DownloadedMedia {
            bytes: test,
            requested_quality: MediaQuality::Standard,
            substituted_filetype: Some(3),
            picture_format: None,
            md5: String::new(),
            sha256: String::new(),
            advertised_size_matches: None,
        };
        assert!(
            verify_download(actual, &DownloadPlan::Cdn(descriptor), Variant::Standard).is_none()
        );
    }

    #[test]
    fn original_picture_offers_accept_unannounced_size_and_refuse_substitution() {
        let text = |size: &str, extra: &str| {
            format!(
            "<msg><img aeskey='000102030405060708090a0b0c0d0e0f' {size} {extra} md5='{}'/></msg>",
            "A".repeat(32)
        )
        };
        let packet = |xml: &str| crate::fixture_message_kind("peer", "self", xml, 17, 50, 3);
        let size = format!("hdlength='{}'", MAX_SOURCE + 1);
        let copy = "cdnbigimgurl='opaque'";
        let raw = packet(&text(&size, copy));
        let msg = wire::decode_add_message(&raw, "self").unwrap();
        assert_eq!(
            offer(&msg, "self").unwrap()["variants"],
            json!(["original"])
        );
        let plan = original_plan(&raw, "self", "peer", "17").unwrap();
        let mut receipt = DownloadReceipt {
            byte_length: (MAX_SOURCE + 1) as u64,
            requested_quality: MediaQuality::Original,
            substituted_filetype: None,
            picture_format: None,
            md5: "a".repeat(32),
            sha256: "b".repeat(64),
            advertised_size_matches: Some(true),
        };
        assert!(verifies_original(&receipt, &plan));
        receipt.substituted_filetype = Some(MediaQuality::Thumbnail.filetype());
        assert!(!verifies_original(&receipt, &plan));
        assert!(original_plan(&raw, "self", "foreign", "17").is_none());
        let unknown = packet(&text("", copy));
        let open_size = original_plan(&unknown, "self", "peer", "17").unwrap();
        assert_eq!(open_size.expected_bytes(), None);
        receipt.substituted_filetype = None;
        assert!(!verifies_original(&receipt, &open_size));
        receipt.advertised_size_matches = None;
        assert!(verifies_original(&receipt, &open_size));
        assert!(!verifies_original(&receipt, &plan));
        receipt.byte_length = MAX_CDN_TRANSFER_BYTES as u64 + 1;
        assert!(!verifies_original(&receipt, &open_size));
        receipt.byte_length = 0;
        assert!(!verifies_original(&receipt, &open_size));
        let zero = packet(&text("hdlength='0'", copy));
        assert!(original_plan(&zero, "self", "peer", "17").is_none());
        let bridge_offer = |packet: &[u8], peer: &str| {
            let control = json!({"account":"self","image":{
                "thread":peer, "server_id":"17", "packet":STANDARD.encode(packet)
            }})
            .to_string();
            unsafe {
                crate::session_ffi::xm_original_picture_offer(control.as_ptr(), control.len())
            }
        };
        assert_eq!(bridge_offer(&raw, "peer"), (MAX_SOURCE + 1) as u64);
        assert_eq!(bridge_offer(&unknown, "peer"), u64::MAX);
        assert_eq!(bridge_offer(&unknown, "elsewhere"), 0);
        assert_eq!(bridge_offer(&zero, "peer"), 0);
        let too_big = packet(&text(
            &format!("hdlength='{}'", MAX_CDN_TRANSFER_BYTES + 1),
            copy,
        ));
        assert!(original_plan(&too_big, "self", "peer", "17").is_none());
        let invalid_route = packet(&text(
            "tphdlength='42'",
            "tphdurl='https://example.invalid/a' tpauthkey='fixture'",
        ));
        assert!(original_plan(&invalid_route, "self", "peer", "17").is_none());
    }

    #[test]
    fn saved_original_recognizes_wxgf_without_subprocess_and_rejects_bad_container() {
        let bytes = include_bytes!("../../../../Fixtures/static.wxgf");
        assert_eq!(saved_format(bytes).unwrap(), "wxgf");
        assert!(saved_format(&bytes[..20]).is_err());
        let jpeg = fixture_preview().unwrap();
        assert_eq!(saved_format(&jpeg).unwrap(), "jpg");
        assert!(saved_format(&jpeg[..jpeg.len() - 2]).is_err());
    }

    #[cfg(any(target_os = "ios", target_os = "macos"))]
    #[test]
    fn wxgf_authenticated_preview_uses_videotoolbox_and_respects_canvas() {
        let fixture = include_bytes!("../../../../Fixtures/static.wxgf");
        let xml = "<msg><img cdnbigimgurl='wxgf-fixture' aeskey='000102030405060708090a0b0c0d0e0f' md5='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'/></msg>";
        let packet = crate::fixture_message_kind("peer", "self", xml, 17, 50, 3);
        let plan = plan_for(&packet, "self", "peer", "17", Variant::Original).unwrap();
        let fetched = |bytes: &[u8]| DownloadedMedia {
            bytes: bytes.to_vec(),
            requested_quality: MediaQuality::Original,
            substituted_filetype: None,
            picture_format: None,
            md5: "a".repeat(32),
            sha256: "b".repeat(64),
            advertised_size_matches: None,
        };
        let Some(Preview::Still {
            bytes: jpeg,
            limited: false,
        }) = verify_download(fetched(fixture), &plan, Variant::Original)
        else {
            panic!("VideoToolbox should decode the synthetic 32×24 WXGF still");
        };
        let pixels = image::load_from_memory_with_format(&jpeg, ImageFormat::Jpeg)
            .unwrap()
            .to_rgb8();
        assert_eq!(pixels.dimensions(), (32, 24));
        assert!(pixels
            .pixels()
            .any(|pixel| pixel[0].abs_diff(pixel[2]) > 30));
        let mut odd = fixture.to_vec();
        odd[7..9].copy_from_slice(&31u16.to_be_bytes());
        odd[9..11].copy_from_slice(&23u16.to_be_bytes());
        assert!(verify_download(fetched(&odd), &plan, Variant::Original).is_some());
        odd[7..9].copy_from_slice(&24u16.to_be_bytes());
        assert!(verify_download(fetched(&odd), &plan, Variant::Original).is_none());
        let mut substitution = fetched(fixture);
        substitution.substituted_filetype = Some(MediaQuality::Thumbnail.filetype());
        assert!(verify_download(substitution, &plan, Variant::Original).is_none());
    }

    #[test]
    fn picture_motion_preserves_gif_timing_and_webp_frames_under_reply_budget() {
        use image::{
            codecs::gif::{GifEncoder, Repeat},
            Delay, Frame, Rgba,
        };
        let gif_source = |count| {
            let mut bytes = Vec::new();
            {
                let mut encoder = GifEncoder::new(&mut bytes);
                encoder.set_repeat(Repeat::Finite(3)).unwrap();
                for index in 0..count {
                    let mut rgba = RgbaImage::from_pixel(
                        8,
                        6,
                        if index % 2 == 0 {
                            Rgba([240, 0, 0, 255])
                        } else {
                            Rgba([0, 80, 220, 255])
                        },
                    );
                    rgba.put_pixel(2, 2, Rgba([0, 0, 0, 0]));
                    let delay = if index % 2 == 0 { 70 } else { 140 };
                    encoder
                        .encode_frame(Frame::from_parts(
                            rgba,
                            0,
                            0,
                            Delay::from_numer_denom_ms(delay, 1),
                        ))
                        .unwrap();
                }
            }
            bytes
        };
        let gif = gif_source(2);
        let Preview::Motion { frames, cycles } = motion_preview(&gif).unwrap() else {
            panic!("GIF should animate")
        };
        assert_eq!(cycles, Some(3));
        assert_eq!(
            frames
                .iter()
                .map(|frame| frame.milliseconds)
                .collect::<Vec<_>>(),
            [70, 140]
        );
        assert!(frames[0].bytes.starts_with(b"\x89PNG"));
        assert_eq!(
            image::load_from_memory(&frames[0].bytes)
                .unwrap()
                .into_rgba8()
                .get_pixel(2, 2)[3],
            0
        );
        assert_ne!(frames[0].bytes, frames[1].bytes);
        let oversized = gif_source(MAX_MOTION_FRAMES + 1);
        assert!(matches!(
            motion_preview(&oversized),
            Some(Preview::Still { limited: true, .. })
        ));
        assert!(motion_preview(&gif[..gif.len() - 1]).is_none());

        let webp = include_bytes!("../../../../Fixtures/two-frame.webp");
        let mut retained_source = webp.to_vec();
        retained_source.extend_from_slice(b"source trailer");
        let Some(output @ Preview::Motion { .. }) = motion_preview(&retained_source) else {
            panic!("animated WebP should keep both frames");
        };
        let reply = output.into_reply();
        let frames = reply["pictureMotion"]["frames"].as_array().unwrap();
        assert_eq!(frames.len(), 2);
        assert_ne!(frames[0]["image"], frames[1]["image"]);
        assert!(reply.to_string().len() <= 2 * 1024 * 1024);
        assert!(motion_preview(&webp[..webp.len() - 2]).is_none());
    }

    #[test]
    fn tall_long_images_decode_to_readable_previews_within_budget() {
        let tall_jpg_img = DynamicImage::new_rgb8(1000, 10000);
        let mut tall_jpg = Cursor::new(Vec::new());
        JpegEncoder::new_with_quality(&mut tall_jpg, 75)
            .encode_image(&tall_jpg_img.to_rgb8())
            .unwrap();
        let jpg_preview = preview(&tall_jpg.into_inner()).expect("tall JPEG should preview");
        assert!(jpg_preview.len() <= MAX_PREVIEW);
        let jpg_dims = ImageReader::with_format(Cursor::new(&jpg_preview), ImageFormat::Jpeg)
            .into_dimensions()
            .unwrap();
        assert!(jpg_dims.1 > 1440);

        let tall_png_img = DynamicImage::new_rgb8(600, 6000);
        let mut tall_png = Cursor::new(Vec::new());
        tall_png_img
            .write_to(&mut tall_png, ImageFormat::Png)
            .unwrap();
        let png_preview = preview(&tall_png.into_inner()).expect("tall PNG should preview");
        assert!(png_preview.len() <= MAX_PREVIEW);
        let png_dims = ImageReader::with_format(Cursor::new(&png_preview), ImageFormat::Jpeg)
            .into_dimensions()
            .unwrap();
        assert!(png_dims.1 > 1440);
    }
}

//! Local preparation only. Photos and AVFoundation supply the mobile input;
//! reuse the upstream transform, limits and GIF validation before an intent
//! can be passed separately to send or Saved.
use anyhow::{ensure, Result};
use serde::Deserialize;
use wechat_media::{prepare_sticker_image, StickerImageOptions, StickerTrim};

pub(crate) const MAX_SOURCE: usize = 12 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct MakerOptions {
    pub(crate) edge: u32,
    pub(crate) trim: Option<StickerTrim>,
}

pub(crate) fn prepare(data: &[u8], mut options: MakerOptions) -> Result<Vec<u8>> {
    ensure!(
        !data.is_empty()
            && data.len() <= MAX_SOURCE
            && matches!(options.edge, 160 | 240 | 320 | 512),
        "Unsupported local sticker request"
    );
    let inspected = wechat_ext_compat::still_image::inspect_still_image(data)?;
    ensure!(
        matches!(
            inspected.content_type.as_str(),
            "image/gif" | "image/png" | "image/jpeg"
        ) && u64::from(inspected.width) * u64::from(inspected.height) * u64::from(inspected.frames)
            <= 80_000_000,
        "Source exceeds mobile image budget"
    );
    let prepared = prepare_sticker_image(
        data,
        &StickerImageOptions {
            fit: true,
            max_edge: Some(options.edge),
            trim: options.trim.take(),
            fps: None,
        },
    )?;
    ensure!(
        prepared.duration_ms <= 10_000 && crate::stickers::valid_image(&prepared.bytes, true),
        "Output exceeds mobile sticker budget"
    );
    Ok(prepared.bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{DynamicImage, ImageFormat, Rgba};
    use std::io::Cursor;

    #[test]
    fn stills_are_converted_and_contained_without_upscaling() {
        let src = image::RgbaImage::from_pixel(512, 256, Rgba([34, 123, 54, 255]));
        let mut png = Cursor::new(Vec::new());
        DynamicImage::ImageRgba8(src)
            .write_to(&mut png, ImageFormat::Png)
            .unwrap();
        let rendered = prepare(
            png.get_ref(),
            MakerOptions {
                edge: 240,
                trim: None,
            },
        )
        .unwrap();
        let meta = wechat_ext_compat::still_image::inspect_still_image(&rendered).unwrap();
        assert_eq!(
            (
                meta.content_type.as_str(),
                meta.width,
                meta.height,
                meta.frames
            ),
            ("image/gif", 240, 120, 1)
        );
        let one = crate::stickers::builtin(0).unwrap();
        assert_eq!(
            prepare(
                one,
                MakerOptions {
                    edge: 320,
                    trim: None
                }
            )
            .unwrap(),
            one
        );
        assert!(prepare(
            one,
            MakerOptions {
                edge: 999,
                trim: None
            }
        )
        .is_err());
    }

    #[test]
    fn gif_trim_preserves_selection_and_refuses_out_of_range_time() {
        let source = crate::stickers::builtin(0).unwrap();
        let result = prepare(
            source,
            MakerOptions {
                edge: 240,
                trim: Some(StickerTrim {
                    start_ms: 110,
                    duration_ms: 330,
                }),
            },
        )
        .unwrap();
        assert_eq!(
            wechat_ext_compat::still_image::inspect_still_image(&result)
                .unwrap()
                .frames,
            3
        );
        assert!(prepare(
            source,
            MakerOptions {
                edge: 240,
                trim: Some(StickerTrim {
                    start_ms: 800,
                    duration_ms: 110
                }),
            }
        )
        .is_err());
    }
}

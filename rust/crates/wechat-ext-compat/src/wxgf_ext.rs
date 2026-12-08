//! Bounded WXGF HEVC still-picture extraction for iOS VideoToolbox decoding.

use anyhow::{ensure, Result};
use std::ops::Range;
use wechat_media::MAX_IMAGE_BYTES;

const MAX_PARTITIONS: usize = 64;
const MAX_NAL_UNITS: usize = 512;
const MAX_NATIVE_PIXELS: u64 = 16_777_216;

struct WxgfPartition {
    range: Range<usize>,
    width: u32,
    height: u32,
}

/// One independently decodable HEVC picture from the representative partition.
/// Parameter sets and slices borrow the original; start codes are excluded.
pub struct WxgfHevcStill<'a> {
    pub width: u32,
    pub height: u32,
    pub parameter_sets: Vec<&'a [u8]>,
    pub slices: Vec<&'a [u8]>,
}

pub fn validate_wxgf_container(bytes: &[u8]) -> Result<()> {
    native_partition(bytes).map(|_| ())
}

/// Select the first complete random-access picture, retaining all its slices.
pub fn wxgf_hevc_still(bytes: &[u8]) -> Result<WxgfHevcStill<'_>> {
    let WxgfPartition {
        range,
        width,
        height,
    } = native_partition(bytes)?;
    let mut still = WxgfHevcStill {
        width,
        height,
        parameter_sets: Vec::new(),
        slices: Vec::new(),
    };
    let mut types = 0u8;
    let mut picture_kind = None;
    let mut complete = false;
    hevc_units(&bytes[range], |kind, nal| {
        if complete {
            return Ok(());
        }
        match kind {
            32..=34 if picture_kind.is_none() => {
                ensure!(nal.len() <= 64 * 1024, "wxgf_partition_limit");
                types |= 1 << (kind - 32);
                if !still.parameter_sets.contains(&nal) {
                    ensure!(still.parameter_sets.len() < 32, "wxgf_partition_limit");
                    still.parameter_sets.push(nal);
                }
            }
            0..=31 => {
                let first = *nal.get(2).ok_or_else(|| anyhow::anyhow!("wxgf_invalid"))? & 0x80 != 0;
                if let Some(previous) = picture_kind {
                    if first {
                        complete = true;
                    } else {
                        ensure!(kind == previous, "wxgf_invalid");
                        still.slices.push(nal);
                    }
                } else if first && (16..=21).contains(&kind) {
                    ensure!(types == 7, "wxgf_invalid");
                    picture_kind = Some(kind);
                    still.slices.push(nal);
                }
            }
            32..=37 | 39 if picture_kind.is_some() => complete = true,
            _ => {}
        }
        Ok(())
    })?;
    ensure!(!still.slices.is_empty(), "wxgf_key_picture_missing");
    Ok(still)
}

fn start_code_length(bytes: &[u8], position: usize) -> usize {
    if bytes.get(position..position + 4) == Some(b"\0\0\0\x01") {
        4
    } else if bytes.get(position..position + 3) == Some(b"\0\0\x01") {
        3
    } else {
        0
    }
}

fn nal_type(bytes: &[u8]) -> Option<u8> {
    let [first, second, ..] = bytes else {
        return None;
    };
    if first & 0x80 != 0 || second & 7 == 0 {
        return None;
    }
    let kind = (first >> 1) & 0x3f;
    (kind <= 40).then_some(kind)
}

fn hevc_units<'a>(
    bytes: &'a [u8],
    mut visit: impl FnMut(u8, &'a [u8]) -> Result<()>,
) -> Result<()> {
    let mut position = 0;
    let mut count = 0;
    while position < bytes.len() {
        let code = start_code_length(bytes, position);
        ensure!(code != 0, "wxgf_invalid");
        let payload = position + code;
        let mut end = payload;
        while end < bytes.len() && start_code_length(bytes, end) == 0 {
            end += 1;
        }
        let nal = &bytes[payload..end];
        let kind = nal_type(nal).ok_or_else(|| anyhow::anyhow!("wxgf_invalid"))?;
        count += 1;
        ensure!(count <= MAX_NAL_UNITS, "wxgf_partition_limit");
        visit(kind, nal)?;
        position = end;
    }
    Ok(())
}

fn validate_hevc(bytes: &[u8]) -> Result<()> {
    let (mut vps, mut sps, mut pps, mut picture) = (false, false, false, false);
    hevc_units(bytes, |kind, _| {
        match kind {
            0..=31 => picture = true,
            32 => vps = true,
            33 => sps = true,
            34 => pps = true,
            _ => {}
        }
        Ok(())
    })?;
    ensure!(vps && sps && pps && picture, "wxgf_invalid");
    Ok(())
}

fn canvas(bytes: &[u8]) -> Result<(usize, u32, u32)> {
    ensure!(
        !bytes.is_empty() && bytes.len() <= MAX_IMAGE_BYTES,
        "image_size_limit"
    );
    ensure!(
        bytes.len() >= 15 && bytes.starts_with(b"wxgf"),
        "wxgf_invalid"
    );
    let header = bytes[4] as usize;
    ensure!(
        header >= 15 && header < bytes.len() && bytes[5..7] == [0, 2],
        "wxgf_invalid"
    );
    let width = u16::from_be_bytes(bytes[7..9].try_into()?) as u32;
    let height = u16::from_be_bytes(bytes[9..11].try_into()?) as u32;
    Ok((header, width, height))
}

fn native_partition(bytes: &[u8]) -> Result<WxgfPartition> {
    let (header, width, height) = canvas(bytes)?;
    ensure!(
        width > 0
            && height > 0
            && width <= 8192
            && height <= 8192
            && u64::from(width) * u64::from(height) <= MAX_NATIVE_PIXELS,
        "image_decode_limit"
    );
    partition_payload(bytes, header, width, height)
}

fn partition_payload(
    bytes: &[u8],
    header: usize,
    width: u32,
    height: u32,
) -> Result<WxgfPartition> {
    let mut position = header + 4;
    let mut largest: Option<Range<usize>> = None;
    let mut count = 0;
    while position < bytes.len() {
        let code = start_code_length(bytes, position);
        if code == 0 {
            position += 1;
            continue;
        }
        let length = u32::from_be_bytes(bytes[position - 4..position].try_into()?) as usize;
        let end = position
            .checked_add(length)
            .filter(|end| *end <= bytes.len());
        let parameter_set = bytes
            .get(position + code..)
            .and_then(nal_type)
            .is_some_and(|kind| matches!(kind, 32..=34));
        if length < code + 2 || end.is_none() || !parameter_set {
            position += 1;
            continue;
        }
        let end = end.unwrap();
        count += 1;
        ensure!(count <= MAX_PARTITIONS, "wxgf_partition_limit");
        if largest.as_ref().is_none_or(|range| length > range.len()) {
            largest = Some(position..end);
        }
        position = end;
    }
    let range = largest.ok_or_else(|| anyhow::anyhow!("wxgf_partition_missing"))?;
    validate_hevc(&bytes[range.clone()])?;
    Ok(WxgfPartition {
        range,
        width,
        height,
    })
}

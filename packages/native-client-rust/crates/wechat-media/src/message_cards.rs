//! Read-only forms from authenticated messages. Parsing does not fetch a
//! profile, contact a map provider, or assume any coordinate system.
use roxmltree::{Document, ParsingOptions};
use serde::Serialize;

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SharedContact {
    pub username: String,
    pub nickname: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StaticLocation {
    pub latitude: f64,
    pub longitude: f64,
    pub name: Option<String>,
    pub address: Option<String>,
    pub scale: Option<i32>,
    pub map_type: Option<String>,
    pub poi_id: Option<String>,
}

fn parse_xml(content: &str, max_bytes: usize) -> Option<Document<'_>> {
    if content.len() > max_bytes {
        return None;
    }
    let uppercase = content.to_ascii_uppercase();
    if uppercase.contains("<!DOCTYPE") || uppercase.contains("<!ENTITY") {
        return None;
    }
    let doc = Document::parse_with_options(
        content,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: 4096,
            ..Default::default()
        },
    )
    .ok()?;
    let root = doc.root_element();
    (root.tag_name().name() == "msg" && root.tag_name().namespace().is_none()).then_some(doc)
}

/// Recognize the attribute-only shared-contact form; don't retain photo URLs
/// or any extra fields from the card.
pub fn parse_shared_contact(content: &str) -> Option<SharedContact> {
    let doc = parse_xml(content, 128 * 1024)?;
    let root = doc.root_element();
    if root
        .children()
        .any(|n| n.is_element() || n.text().is_some_and(|s| !s.trim().is_empty()))
        || root.attributes().any(|a| a.namespace().is_some())
    {
        return None;
    }
    let username = root.attribute("username")?;
    if username.is_empty()
        || username.len() > 256
        || username
            .chars()
            .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let nickname = root.attribute("nickname").unwrap_or("");
    if nickname.len() > 4096 || nickname.chars().any(char::is_control) {
        return None;
    }
    Some(SharedContact {
        username: username.into(),
        nickname: (!nickname.trim().is_empty()).then(|| nickname.to_owned()),
    })
}

/// Recognize one exact static pin. Live location messages and ambiguous XML
/// are not valid pins. The numeric coordinates are returned without conversion.
pub fn parse_static_location(content: &str) -> Option<StaticLocation> {
    let doc = parse_xml(content, 256 * 1024)?;
    if doc
        .descendants()
        .any(|n| n.ancestors().take(34).count() > 32)
    {
        return None;
    }
    let mut pins = doc
        .root_element()
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == "location");
    let pin = pins.next()?;
    if pins.next().is_some()
        || pin.tag_name().namespace().is_some()
        || pin.children().any(|n| n.is_element())
        || pin.attributes().any(|a| a.namespace().is_some())
    {
        return None;
    }
    let latitude = pin.attribute("x")?.parse::<f64>().ok()?;
    let longitude = pin.attribute("y")?.parse::<f64>().ok()?;
    if !latitude.is_finite()
        || !longitude.is_finite()
        || !(-90.0..=90.0).contains(&latitude)
        || !(-180.0..=180.0).contains(&longitude)
    {
        return None;
    }
    let text = |key, max| -> Option<Option<String>> {
        let value = pin.attribute(key).unwrap_or("").trim();
        if value.len() > max || value.chars().any(char::is_control) {
            return None;
        }
        Some((!value.is_empty()).then(|| value.to_owned()))
    };
    Some(StaticLocation {
        latitude,
        longitude,
        name: text("poiname", 4096)?,
        address: text("label", 4096)?,
        scale: pin
            .attribute("scale")
            .filter(|s| !s.is_empty())
            .map(str::parse)
            .transpose()
            .ok()?,
        map_type: text("maptype", 1024)?,
        poi_id: text("poiid", 1024)?,
    })
}

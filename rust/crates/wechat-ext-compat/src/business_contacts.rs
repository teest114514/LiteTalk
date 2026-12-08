//! Parse verified business contacts once for the desktop projection and mobile display.
use anyhow::{bail, Result};
use wechat_protocol::{protobuf as p, wire::ContactRecord};

/// The retained business contact data from an authenticated record.
pub struct BusinessContactMetadata {
    /// Explicit service subtype; absence is not proof of a public account.
    pub service_type: Option<i32>,
    pub accept_type: i32,
    pub child_type: i32,
    pub brand_flag: u32,
    pub home_url: String,
    pub external_info: String,
    pub brand_info: String,
    pub brand_icon_url: String,
    pub brand_list: String,
    pub belong: String,
}

const MAX_BUSINESS_TEXT: usize = 256 * 1024;

fn string(fields: &[p::Field], number: u32) -> Result<String> {
    let Some(bytes) = p::optional_data(fields, number)? else {
        return Ok(String::new());
    };
    if bytes.len() > MAX_BUSINESS_TEXT {
        bail!("business_metadata_capacity_exceeded");
    }
    Ok(std::str::from_utf8(bytes)?.to_owned())
}

/// Ordinary contact updates carry a complete business record when admitted by
/// the incoming verification flag. Missing optional metadata uses its defaults.
pub fn business_contact_metadata(
    record: &ContactRecord,
) -> Result<Option<BusinessContactMetadata>> {
    let fields = p::decode(&record.raw)?;
    let verify = match p::optional(&fields, 24)? {
        Some(p::Value::Varint(value)) => u32::try_from(*value)?,
        Some(_) => bail!("invalid_business_metadata"),
        None => return Ok(None),
    };
    if verify & 8 == 0 {
        return Ok(None);
    }
    let mut patch = BusinessContactMetadata {
        service_type: None,
        accept_type: 0,
        child_type: 0,
        brand_flag: 0,
        home_url: String::new(),
        external_info: String::new(),
        brand_info: String::new(),
        brand_icon_url: String::new(),
        brand_list: string(&fields, 41)?,
        belong: String::new(),
    };
    if let Some(bytes) = p::optional_data(&fields, 42)? {
        let customized = p::decode(bytes)?;
        patch.brand_flag = match p::optional(&customized, 1)? {
            Some(p::Value::Varint(value)) => u32::try_from(*value)?,
            Some(_) => bail!("invalid_business_metadata"),
            None => 0,
        };
        patch.external_info = string(&customized, 2)?;
        patch.brand_info = string(&customized, 3)?;
        patch.brand_icon_url = string(&customized, 4)?;
    }
    // The complete external document is retained in the official business row.
    // Failed/non-object JSON leaves the optional subtype and other defaults.
    if let Ok(serde_json::Value::Object(object)) = serde_json::from_str(&patch.external_info) {
        let integer = |object: &serde_json::Map<String, serde_json::Value>, key| {
            object
                .get(key)
                .and_then(serde_json::Value::as_i64)
                .and_then(|value| i32::try_from(value).ok())
                .unwrap_or(0)
        };
        patch.service_type = object
            .get("ServiceType")
            .and_then(serde_json::Value::as_i64)
            .and_then(|value| i32::try_from(value).ok());
        patch.accept_type = integer(&object, "ConnectorMsgType");
        if let Some(serde_json::Value::Object(enterprise)) = object.get("EnterpriseBizInfo") {
            patch.child_type = integer(enterprise, "child_type");
            patch.belong = enterprise
                .get("belong")
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default()
                .into();
            patch.home_url = enterprise
                .get("home_url")
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default()
                .into();
        }
    }
    Ok(Some(patch))
}

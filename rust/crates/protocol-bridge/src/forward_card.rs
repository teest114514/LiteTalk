//! Build forwarded location and ordinary webpage cards from bounded reviewed fields.
//! Neither variant accepts XML, arbitrary element names or transfer credentials.
use anyhow::{ensure, Context, Result};
use quick_xml::{
    events::{BytesStart, Event},
    Writer,
};
use serde::Deserialize;
use wechat_protocol::forward::{
    validate_location_xml, RecordDataItem, RecordLocationItem, RecordWebUrlItem,
};

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Pin {
    lat: f64,
    lng: f64,
    scale: Option<i32>,
    name: Option<String>,
    address: Option<String>,
    map_type: Option<String>,
    poi_id: Option<String>,
}
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Web {
    title: String,
    url: String,
    summary: Option<String>,
    thumbnail_url: Option<String>,
}
#[derive(Debug, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(super) enum Card {
    Contact(crate::forward_contact::Contact),
    Location(Pin),
    Web(Web),
    Rich(crate::forward_app::Share),
    Record(crate::forward_record::Record),
}
pub(super) enum Single {
    Contact(u32, String),
    Location(String),
    App(u32, String),
}

impl Card {
    pub(super) fn preview(&self) -> &str {
        match self {
            Self::Contact(c) => c.nickname.as_deref().unwrap_or(&c.username),
            Self::Location(pin) => pin.name.as_deref().unwrap_or("位置"),
            Self::Web(card) => &card.title,
            Self::Rich(card) => card.preview(),
            Self::Record(card) => &card.title,
        }
    }
    pub(super) fn project(
        self,
        own: &str,
        item: &mut RecordDataItem,
        separate: bool,
    ) -> Result<Single> {
        match self {
            Self::Contact(c) => Ok(Single::Contact(c.message_type, c.xml()?)),
            Self::Location(pin) => {
                ensure!(
                    pin.lat.is_finite()
                        && (-90.0..=90.0).contains(&pin.lat)
                        && pin.lng.is_finite()
                        && (-180.0..=180.0).contains(&pin.lng),
                    "invalid coordinates"
                );
                let lat = pin.lat.to_string();
                let lng = pin.lng.to_string();
                let scale = pin.scale.map(|v| v.to_string());
                let mut tag = BytesStart::new("location");
                for (key, val, cap) in [
                    ("x", Some(&lat), 32),
                    ("y", Some(&lng), 32),
                    ("scale", scale.as_ref(), 32),
                    ("label", pin.address.as_ref(), 4096),
                    ("poiname", pin.name.as_ref(), 4096),
                    ("maptype", pin.map_type.as_ref(), 1024),
                    ("poiid", pin.poi_id.as_ref(), 1024),
                ] {
                    if let Some(value) = val {
                        ensure!(
                            value.len() <= cap && !value.chars().any(char::is_control),
                            "invalid location field"
                        );
                        tag.push_attribute((key, value.as_str()));
                    }
                }
                let mut w = Writer::new(Vec::new());
                w.create_element("msg")
                    .write_inner_content(|w| w.write_event(Event::Empty(tag)))?;
                let xml = validate_location_xml(&String::from_utf8(w.into_inner())?)?;
                item.datatype = 6;
                item.data_title = pin.name.clone();
                item.data_desc = pin.address.clone();
                item.location = Some(RecordLocationItem {
                    lng,
                    lat,
                    scale: pin.scale,
                    label: pin.address,
                    poiname: pin.name,
                    poiid: pin.poi_id,
                });
                Ok(Single::Location(xml))
            }
            Self::Record(r) => Ok(Single::App(19, r.project(own, item)?)),
            Self::Rich(card) => Ok(Single::App(card.kind, card.project(own, item, separate)?)),
            Self::Web(web) => {
                let fields = crate::text_send::ShareFields {
                    title: web.title,
                    url: web.url,
                    summary: web.summary,
                    thumbnail_url: web.thumbnail_url,
                };
                let xml = fields.build(own).context("invalid web card")?;
                let url =
                    crate::message_projection::canonical_web(&fields.url).context("invalid URL")?;
                item.datatype = 5;
                item.data_title = Some(fields.title.clone());
                item.data_desc = fields.summary.clone();
                item.link = Some(url.clone());
                item.web_url = Some(RecordWebUrlItem {
                    page_title: fields.title,
                    page_desc: fields.summary.unwrap_or_default(),
                    clean_url: url,
                    page_thumb_url: fields
                        .thumbnail_url
                        .as_deref()
                        .and_then(crate::message_projection::canonical_thumbnail),
                });
                Ok(Single::App(5, xml))
            }
        }
    }
}

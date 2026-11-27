use anyhow::Result;
use wechat_profile::BusinessContactProjection;
use wechat_protocol::{business_contacts::business_contact_metadata, wire::ContactRecord};

pub(crate) fn business_contact_patch(
    record: &ContactRecord,
) -> Result<Option<BusinessContactProjection>> {
    Ok(
        business_contact_metadata(record)?.map(|read| BusinessContactProjection {
            service_type: read.service_type.unwrap_or_default(),
            accept_type: read.accept_type,
            child_type: read.child_type,
            brand_flag: read.brand_flag,
            home_url: read.home_url,
            external_info: read.external_info,
            brand_info: read.brand_info,
            brand_icon_url: read.brand_icon_url,
            brand_list: read.brand_list,
            belong: read.belong,
        }),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use wechat_protocol::protobuf as p;

    fn text(number: u32, value: &str) -> Vec<u8> {
        p::bytes(number, value.as_bytes())
    }

    fn record(raw: Vec<u8>) -> ContactRecord {
        let mut fields = p::bytes(1, &text(1, "gh_synthetic"));
        fields.extend(raw);
        wechat_protocol::wire::decode_contact_record(&fields).unwrap()
    }

    #[test]
    fn business_presence_and_defaults_follow_the_incoming_verification_flag() {
        assert!(business_contact_patch(&record(vec![])).unwrap().is_none());
        assert!(business_contact_patch(&record(p::uint(24, 1)))
            .unwrap()
            .is_none());
        let patch = business_contact_patch(&record(p::uint(24, 8)))
            .unwrap()
            .unwrap();
        assert_eq!(patch.service_type, 0);
        assert!(patch.external_info.is_empty());
        assert!(patch.brand_info.is_empty());
    }

    #[test]
    fn independent_nested_wire_fixture_keeps_the_three_brand_fields_separate() {
        // CustomizedInfo: f1 scalar, f2 external JSON, f3 brand info, f4 icon.
        let mut customized = p::uint(1, 17);
        customized.extend(text(2, r#"{"ServiceType":1,"ConnectorMsgType":2,"EnterpriseBizInfo":{"child_type":3,"belong":"parent","home_url":"https://example.com"}}"#));
        customized.extend(text(3, "brand-info"));
        customized.extend(text(4, "https://example.com/icon"));
        let mut raw = p::uint(24, 24);
        raw.extend(text(41, "brand-list"));
        raw.extend(p::bytes(42, &customized));
        let patch = business_contact_patch(&record(raw)).unwrap().unwrap();
        assert_eq!(patch.service_type, 1);
        assert_eq!(patch.accept_type, 2);
        assert_eq!(patch.child_type, 3);
        assert_eq!(patch.brand_flag, 17);
        assert_eq!(patch.brand_list, "brand-list");
        assert_eq!(patch.brand_info, "brand-info");
        assert_eq!(patch.brand_icon_url, "https://example.com/icon");
        assert_eq!(patch.belong, "parent");
    }

    #[test]
    fn non_integer_or_invalid_json_uses_defaults_and_bad_wire_is_retained_as_an_error() {
        for external in [
            "invalid",
            "[]",
            r#"{"ServiceType":true}"#,
            r#"{"ServiceType":"1"}"#,
            r#"{"ServiceType":1.0}"#,
            r#"{"ServiceType":1e0}"#,
            r#"{"ServiceType":2147483648}"#,
            r#"{"ServiceType":4294967295}"#,
        ] {
            let mut raw = p::uint(24, 8);
            raw.extend(p::bytes(42, &text(2, external)));
            let patch = business_contact_patch(&record(raw)).unwrap().unwrap();
            assert_eq!(patch.service_type, 0);
            assert_eq!(patch.external_info, external);
        }
        let mut raw = p::uint(24, 8);
        raw.extend(p::uint(42, 1));
        assert!(business_contact_patch(&record(raw)).is_err());
    }
}

//! Read-only projection of native favorite XML. Never return raw XML, CDN
//! locators, encryption keys, account identifiers or mini-app routing tokens.
use super::clean;
use roxmltree::{Document, Node};
const MAX_XML: usize = 512 * 1024;

pub(super) fn document(raw: &[u8]) -> Option<Document<'_>> {
    if raw.len() > MAX_XML {
        return None;
    }
    let doc = Document::parse_with_options(
        std::str::from_utf8(raw).ok()?,
        roxmltree::ParsingOptions {
            allow_dtd: false,
            nodes_limit: 16_384,
            ..Default::default()
        },
    )
    .ok()?;
    doc.root_element().has_tag_name("favitem").then_some(doc)
}

pub(super) fn one<'a, 'input: 'a>(node: Node<'a, 'input>, name: &str) -> Option<Node<'a, 'input>> {
    let mut children = node.children().filter(|n| n.has_tag_name(name));
    let first = children.next()?;
    children.next().is_none().then_some(first)
}

pub(super) fn leaf<'a>(node: Node<'a, '_>, name: &str) -> Option<&'a str> {
    let node = one(node, name)?;
    let mut children = node.children();
    let text = children.next()?;
    if children.next().is_none() && text.is_text() {
        text.text()
    } else {
        None
    }
}

pub(super) fn display(node: Node<'_, '_>, name: &str, limit: usize) -> String {
    clean(leaf(node, name).unwrap_or_default(), limit)
}

fn link(root: Node<'_, '_>) -> Option<String> {
    let source = one(root, "source").and_then(|node| leaf(node, "link"));
    let web = one(root, "weburlitem").and_then(|node| leaf(node, "clean_url"));
    let raw = source.or(web)?;
    wechat_ext_favorites::favorite_web_address(raw).ok()
}

pub(super) struct LinkEdit<'a> {
    raw: &'a str,
    old_title: String,
    old_address: String,
    version: u32,
    ranges: [(std::ops::Range<usize>, &'static str); 5],
}

// Whole-item edits require the exact self-created simple link shape. Do not
// carry another website's thumbnail, app share payload or divergent canonical
// URL into a replacement. Everything else remains byte-for-byte identical.
pub(super) fn link_edit<'a>(bytes: &'a [u8], owner: &str) -> Option<LinkEdit<'a>> {
    let raw = std::str::from_utf8(bytes).ok()?;
    if raw.len() > 16_384 || !raw.starts_with("<favitem") {
        return None;
    }
    let doc = document(bytes)?;
    let root = doc.root_element();
    if root.attribute("type") != Some("5")
        || !root.children().filter(|n| n.is_element()).all(|n| {
            matches!(
                n.tag_name().name(),
                "title" | "source" | "weburlitem" | "taglist" | "tagidlist" | "deviceid"
            )
        })
    {
        return None;
    }
    let source = one(root, "source")?;
    let web = one(root, "weburlitem")?;
    if source.attribute("sourcetype") != Some("6")
        || leaf(source, "fromusr") != Some(owner)
        || !web
            .children()
            .filter(|n| n.is_element())
            .all(|n| matches!(n.tag_name().name(), "pagetitle" | "clean_url"))
    {
        return None;
    }
    let address = leaf(source, "link")?;
    let title = leaf(root, "title")?;
    if leaf(web, "clean_url") != Some(address)
        || leaf(web, "pagetitle") != Some(title)
        || title.trim().is_empty()
        || clean(title, 256) != title
    {
        return None;
    }
    wechat_ext_favorites::favorite_web_address(address).ok()?;
    let version = root.attribute_node("version")?;
    let original = version.value().parse::<u32>().ok()?.checked_add(1)?;
    let range = |node, name| {
        let element = one(node, name)?;
        (element.attributes().len() == 0).then(|| element.range())
    };
    Some(LinkEdit {
        raw,
        old_title: title.to_owned(),
        old_address: address.to_owned(),
        version: original,
        ranges: [
            (version.range_value(), ""),
            (range(root, "title")?, "title"),
            (range(source, "link")?, "link"),
            (range(web, "pagetitle")?, "pagetitle"),
            (range(web, "clean_url")?, "clean_url"),
        ],
    })
}

impl LinkEdit<'_> {
    pub(super) fn revise(mut self, title: &str, address: &str) -> Option<String> {
        let title = title.trim();
        if title.is_empty() || clean(title, 256) != title {
            return None;
        }
        let address = wechat_ext_favorites::favorite_web_address(address).ok()?;
        if title == self.old_title && address == self.old_address {
            return None;
        }
        let escaped = |text: &str| {
            text.replace('&', "&amp;")
                .replace('<', "&lt;")
                .replace('>', "&gt;")
        };
        let mut output = self.raw.to_owned();
        self.ranges
            .sort_unstable_by_key(|(range, _)| std::cmp::Reverse(range.start));
        for (range, name) in self.ranges {
            let value = match name {
                "link" | "clean_url" => format!("<{name}>{}</{name}>", escaped(&address)),
                "title" | "pagetitle" => format!("<{name}>{}</{name}>", escaped(title)),
                _ => self.version.to_string(),
            };
            output.replace_range(range, &value);
        }
        (output.len() <= 32 * 1024 && document(output.as_bytes()).is_some()).then_some(output)
    }
}

pub(super) fn web_link(raw: &[u8]) -> Option<String> {
    let doc = document(raw)?;
    let root = doc.root_element();
    (root.attribute("type") == Some("5"))
        .then(|| link(root))
        .flatten()
}

pub(super) fn preview_text(raw: &[u8]) -> String {
    document(raw)
        .and_then(|doc| {
            let root = doc.root_element();
            (root.attribute("type") == Some("5"))
                .then(|| one(root, "weburlitem").map(|node| display(node, "pagedesc", 8192)))
                .flatten()
        })
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn favorites_owned_link_edit_changes_only_the_two_display_and_address_fields_and_version() {
        let before = r#"<favitem type="5" version="9"><title>Old &amp; Title</title><source sourcetype="6"><fromusr>owner</fromusr><sourceid>1</sourceid><link>https://example.test/old</link></source><weburlitem><pagetitle>Old &amp; Title</pagetitle><clean_url>https://example.test/old</clean_url></weburlitem><taglist><tag>keep</tag></taglist></favitem>"#;
        let after = link_edit(before.as_bytes(), "owner")
            .unwrap()
            .revise("New & Title", "https://example.test/new?a=1&b=2")
            .unwrap();
        assert_eq!(
            after,
            before
                .replace("version=\"9\"", "version=\"10\"")
                .replace("Old &amp; Title", "New &amp; Title")
                .replace("old", "new?a=1&amp;b=2")
        );
        assert!(link_edit(before.as_bytes(), "other").is_none());
        assert!(link_edit(
            before
                .replace(
                    "</weburlitem>",
                    "<pagethumb_url>remote</pagethumb_url></weburlitem>"
                )
                .as_bytes(),
            "owner"
        )
        .is_none());
        assert!(link_edit(
            before
                .replace(
                    "<clean_url>https://example.test/old",
                    "<clean_url>https://example.test/unrelated"
                )
                .as_bytes(),
            "owner"
        )
        .is_none());
        let invalid = link_edit(before.as_bytes(), "owner").unwrap();
        assert!(invalid
            .revise("OK", "https:///had-no-authority.test/")
            .is_none());
    }
}

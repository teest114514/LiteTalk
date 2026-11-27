//! Display-only rendering of appmsg subtype 19 (Combine and Forward).
//! Parse each XML layer once; message text is never searched for metadata.
use roxmltree::{Document, Node, ParsingOptions};

const MAX_XML_BYTES: usize = 1024 * 1024;
const MAX_PARSED_BYTES: usize = 2 * MAX_XML_BYTES;
const MAX_XML_NODES: u32 = 20_000;
const MAX_ITEMS: usize = 500;
const MAX_DEPTH: usize = 4;
const MAX_OUTPUT_BYTES: usize = 64 * 1024;
const TRUNCATED: &str = "\n[Chat History truncated]";
const UNAVAILABLE: &str = "[Chat History unavailable]";

fn parse(xml: &str) -> Option<Document<'_>> {
    if xml.len() > MAX_XML_BYTES {
        return None;
    }
    Document::parse_with_options(
        xml,
        ParsingOptions {
            allow_dtd: false,
            nodes_limit: MAX_XML_NODES,
            ..Default::default()
        },
    )
    .ok()
}

fn child<'a, 'input>(node: Node<'a, 'input>, name: &str) -> Option<Node<'a, 'input>> {
    node.children()
        .find(|node| node.has_tag_name(name) && node.tag_name().namespace().is_none())
}

/// Only direct text, including CDATA. XML entities have already been decoded
/// by roxmltree at this layer; do not unescape this string a second time.
fn text(node: Node<'_, '_>) -> Option<String> {
    let value: String = node
        .children()
        .filter(|node| node.is_text())
        .filter_map(|node| node.text())
        .collect();
    let value = value.trim();
    (!value.is_empty()).then(|| value.to_owned())
}

fn field(node: Node<'_, '_>, name: &str) -> Option<String> {
    text(child(node, name)?)
}

fn utf8_prefix(value: &str, max_bytes: usize) -> &str {
    let mut end = max_bytes.min(value.len());
    while !value.is_char_boundary(end) {
        end -= 1;
    }
    &value[..end]
}

/// Keep the legacy title-only fallback, but never return unbounded XML.
fn fallback_title(title: &str) -> String {
    if title.is_empty() {
        return "[Chat History unavailable]".into();
    }
    if title.len() <= MAX_OUTPUT_BYTES {
        return title.to_owned();
    }
    format!(
        "{}{TRUNCATED}",
        utf8_prefix(title, MAX_OUTPUT_BYTES - TRUNCATED.len())
    )
}

#[derive(Default)]
struct Renderer {
    output: String,
    items: usize,
    parsed_bytes: usize,
    truncated: bool,
}

impl Renderer {
    fn line(&mut self, depth: usize, value: &str) {
        if self.truncated {
            return;
        }
        let line = format!(
            "{}{}{value}",
            if self.output.is_empty() { "" } else { "\n" },
            "  ".repeat(depth)
        );
        let available = (MAX_OUTPUT_BYTES - TRUNCATED.len()).saturating_sub(self.output.len());
        if line.len() > available {
            self.output.push_str(utf8_prefix(&line, available));
            self.truncate();
        } else {
            self.output.push_str(&line);
        }
    }

    fn truncate(&mut self) {
        if !self.truncated {
            self.output.push_str(TRUNCATED);
            self.truncated = true;
        }
    }

    /// recorditem and recordxml can contain escaped/CDATA XML or an actual
    /// recordinfo element. Both forms occur without changing message semantics.
    fn embedded_record(&mut self, container: Node<'_, '_>, depth: usize) -> bool {
        if let Some(record) = child(container, "recordinfo") {
            return self.record(record, depth);
        }
        let Some(xml) = text(container) else {
            return false;
        };
        if xml.len() > MAX_XML_BYTES || self.parsed_bytes + xml.len() > MAX_PARSED_BYTES {
            self.truncate();
            return true;
        }
        self.parsed_bytes += xml.len();
        let Some(document) = parse(&xml) else {
            return false;
        };
        self.record(document.root_element(), depth)
    }

    fn record(&mut self, record: Node<'_, '_>, depth: usize) -> bool {
        if !record.has_tag_name("recordinfo") || record.tag_name().namespace().is_some() {
            return false;
        }
        let Some(list) = child(record, "datalist") else {
            return false;
        };
        for item in list
            .children()
            .filter(|node| node.has_tag_name("dataitem") && node.tag_name().namespace().is_none())
        {
            if self.truncated {
                break;
            }
            if self.items == MAX_ITEMS {
                self.truncate();
                break;
            }
            self.items += 1;
            let sender = field(item, "sourcename")
                .or_else(|| field(item, "displayname"))
                .or_else(|| {
                    child(item, "dataitemsource").and_then(|source| {
                        field(source, "sourcename").or_else(|| field(source, "displayname"))
                    })
                })
                .unwrap_or_default();
            let body = field(item, "datatitle")
                .or_else(|| field(item, "datadesc"))
                .unwrap_or_else(|| "[media]".into());
            let nested = child(item, "recordxml");
            let body = if nested.is_some() || item.attribute("datatype") == Some("17") {
                format!("[Chat History] {body}")
            } else {
                body
            };
            self.line(
                depth,
                &if sender.is_empty() {
                    body
                } else {
                    format!("{sender}: {body}")
                },
            );
            if self.truncated {
                break;
            }
            if let Some(nested) = nested {
                if depth == MAX_DEPTH {
                    self.line(depth + 1, "[Nested chat history omitted: depth limit]");
                } else if !self.embedded_record(nested, depth + 1) {
                    self.line(depth + 1, "[Nested chat history unavailable]");
                }
            } else if item.attribute("datatype") == Some("17") {
                self.line(depth + 1, "[Nested chat history unavailable]");
            }
        }
        true
    }
}

/// None means this is not a well-formed outer subtype-19 message. Other appmsg
/// types retain their existing formatting. Missing/invalid records use a title
/// fallback, not raw XML; missing nested records are labeled explicitly.
pub fn render(content: &str) -> Option<String> {
    let document = parse(content)?;
    let root = document.root_element();
    if !root.has_tag_name("msg") || root.tag_name().namespace().is_some() {
        return None;
    }
    let app = child(root, "appmsg")?;
    if field(app, "type")?.parse::<i32>().ok()? != 19 {
        return None;
    }
    let title = field(app, "title").unwrap_or_default();
    let Some(record) = child(app, "recorditem") else {
        return Some(fallback_title(&title));
    };
    let mut renderer = Renderer {
        parsed_bytes: content.len(),
        ..Default::default()
    };
    renderer.line(
        0,
        &if title.is_empty() {
            "[Chat History]".into()
        } else {
            format!("[Chat History] {title}")
        },
    );
    let valid = renderer.embedded_record(record, 0);
    if !renderer.truncated && (!valid || renderer.items == 0) {
        return Some(fallback_title(&title));
    }
    Some(renderer.output)
}

fn unavailable_stub_body(title: &str, description: Option<&str>) -> String {
    let title = title.trim();
    let description = description
        .map(str::trim)
        .filter(|value| !value.is_empty() && *value != title);
    if title.is_empty() && description.is_none() {
        return UNAVAILABLE.into();
    }
    let mut prefix = if title.is_empty() {
        "[Chat History]".to_owned()
    } else {
        format!("[Chat History] {title}")
    };
    if let Some(des) = description {
        prefix.push('\n');
        prefix.push_str(des);
    }
    let trailer = format!("\n{UNAVAILABLE}");
    let budget = MAX_OUTPUT_BYTES.saturating_sub(trailer.len());
    if prefix.len() > budget {
        prefix = utf8_prefix(&prefix, budget).to_owned();
    }
    format!("{prefix}{trailer}")
}

/// Render an unexpanded subtype-40 ("BigXml") forwarded chat-history stub.
///
/// Only handles subtype-40 messages whose `<realinnertype>` is `19` (or that
/// carry an inline `<recorditem>` without a conflicting `<realinnertype>`).
/// When an inline `<recorditem>` is present and valid, its entries are rendered
/// identically to subtype 19; otherwise an explicit unavailable marker is
/// returned so callers can distinguish an unexpanded card from empty content.
pub fn render_big_xml(content: &str) -> Option<String> {
    let document = parse(content)?;
    let root = document.root_element();
    if !root.has_tag_name("msg") || root.tag_name().namespace().is_some() {
        return None;
    }
    let app = child(root, "appmsg")?;
    if field(app, "type")?.parse::<i32>().ok()? != 40 {
        return None;
    }
    let real_inner_type = field(app, "realinnertype").and_then(|v| v.parse::<i32>().ok());
    let record = child(app, "recorditem");
    match real_inner_type {
        Some(19) => {}
        None if record.is_some() => {}
        _ => return None,
    }
    let title = field(app, "title").unwrap_or_default();
    let description = field(app, "des");
    if let Some(record) = record {
        let mut renderer = Renderer {
            parsed_bytes: content.len(),
            ..Default::default()
        };
        renderer.line(
            0,
            &if title.is_empty() {
                "[Chat History]".into()
            } else {
                format!("[Chat History] {title}")
            },
        );
        let valid = renderer.embedded_record(record, 0);
        if renderer.truncated || (valid && renderer.items > 0) {
            return Some(renderer.output);
        }
    }
    Some(unavailable_stub_body(&title, description.as_deref()))
}

/// Maximum expanded payload supported by the direct attachment protocol.
pub const MAX_FORWARDED_XML_BYTES: usize = MAX_XML_BYTES;

/// Metadata from a recognized forwarding record. No nested attachment locator
/// or link is emitted for display.
pub struct ForwardedPreview {
    /// Title of the forwarded bundle.
    pub title: Option<String>,
    /// Sender-supplied summary, kept distinct from decoded record entries.
    pub summary: Option<String>,
    /// Entries rendered as plain text in original order.
    pub transcript: Option<String>,
    /// Whether entries were clipped to the portable renderer's resource limits.
    pub truncated: bool,
    /// Present only on an unambiguous subtype-40 stub with subtype-19 content.
    pub download: Option<ForwardedStub>,
}

/// Locator fields only; the authenticated message supplies peer and server ID.
pub struct ForwardedStub {
    /// App ID, empty when omitted by the stub.
    pub app_id: String,
    /// SDK version, zero when omitted by the stub.
    pub sdk_version: u32,
    /// Attachment ID, empty when omitted by the stub.
    pub media_id: String,
    /// Nonzero length hint when the stub provides it.
    pub total_length: u32,
}

fn strict_child<'a, 'i>(parent: Node<'a, 'i>, name: &str) -> Option<Option<Node<'a, 'i>>> {
    let mut matches = parent
        .children()
        .filter(|n| n.is_element() && n.tag_name().name() == name);
    let Some(first) = matches.next() else {
        return Some(None);
    };
    (first.tag_name().namespace().is_none() && matches.next().is_none()).then_some(Some(first))
}

fn strict_field(parent: Node<'_, '_>, name: &str) -> Option<Option<String>> {
    let Some(node) = strict_child(parent, name)? else {
        return Some(None);
    };
    if node.children().any(|n| n.is_element()) {
        return None;
    }
    Some(text(node))
}

fn strict_stub(app: Node<'_, '_>) -> Option<ForwardedStub> {
    let safe = |value: &str, max| value.len() <= max && !value.chars().any(char::is_control);
    let app_id = app.attribute("appid").unwrap_or_default();
    if !safe(app_id, 512) || strict_field(app, "realinnertype")?? != "19" {
        return None;
    }
    let sdk_version = match app.attribute("sdkver") {
        Some(value) => value.trim().parse::<u32>().ok()?,
        None => 0,
    };
    let attach = strict_child(app, "appattach")?;
    let (media_id, total_length) = match attach {
        Some(node) => {
            let media_id = strict_field(node, "attachid")?.unwrap_or_default();
            if !safe(&media_id, 2048) {
                return None;
            }
            let len = match strict_field(node, "totallen")? {
                Some(value) => value.parse::<u32>().ok()?,
                None => 0,
            };
            if len as usize > MAX_XML_BYTES {
                return None;
            }
            (media_id, len)
        }
        None => (String::new(), 0),
    };
    Some(ForwardedStub {
        app_id: app_id.into(),
        sdk_version,
        media_id,
        total_length,
    })
}

fn bounded_metadata(app: Node<'_, '_>, name: &str) -> Option<String> {
    let value = strict_field(app, name)??;
    Some(utf8_prefix(&value, 4096).to_owned())
}

fn inspect(content: &str, direct_only: bool) -> Option<ForwardedPreview> {
    let document = parse(content)?;
    if document
        .descendants()
        .any(|n| n.ancestors().take(34).count() > 32)
    {
        return None;
    }
    let root = document.root_element();
    if root.tag_name().namespace().is_some() {
        return None;
    }
    let app = match root.tag_name().name() {
        "msg" => strict_child(root, "appmsg")??,
        "appmsg" => root,
        _ => return None,
    };
    let subtype = strict_field(app, "type")??.parse::<u32>().ok()?;
    let record = strict_child(app, "recorditem")?;
    let mut download = None;
    match subtype {
        19 => {}
        40 if !direct_only => match strict_field(app, "realinnertype")?.as_deref() {
            Some("19") => download = strict_stub(app),
            None if record.is_some() => {}
            _ => return None,
        },
        _ => return None,
    }
    let mut renderer = Renderer {
        parsed_bytes: content.len(),
        ..Default::default()
    };
    let valid = record.is_some_and(|node| renderer.embedded_record(node, 0));
    let has_entries = renderer.truncated || (valid && renderer.items > 0);
    let transcript = has_entries
        .then(|| {
            let bytes = renderer
                .output
                .strip_suffix(TRUNCATED)
                .unwrap_or(&renderer.output);
            bytes.trim_end().to_owned()
        })
        .filter(|value| !value.is_empty());
    let download = if transcript.is_none() && !renderer.truncated {
        download
    } else {
        None
    };
    Some(ForwardedPreview {
        title: bounded_metadata(app, "title"),
        summary: bounded_metadata(app, "des"),
        transcript,
        truncated: renderer.truncated,
        download,
    })
}

/// Inspect a full received message after the caller strips its verified group
/// envelope, if any. Unknown and conflicting message types are not recognized.
pub fn preview(content: &str) -> Option<ForwardedPreview> {
    inspect(content, false)
}

/// Decode the completed subtype-19 payload of a direct attachment fetch.
/// The native operation may return an app fragment followed by sender metadata.
pub fn expanded(raw: &[u8]) -> Option<ForwardedPreview> {
    if raw.is_empty() || raw.len() > MAX_XML_BYTES {
        return None;
    }
    let text = std::str::from_utf8(raw).ok()?;
    let mut content = text.trim_start_matches('\u{feff}').trim_start();
    if let Some(rest) = content
        .strip_prefix("<?xml")
        .filter(|v| v.starts_with(char::is_whitespace))
    {
        content = rest.get(rest.find("?>")? + 2..)?.trim_start();
    }
    while let Some(rest) = content.strip_prefix("<!--") {
        content = rest.get(rest.find("-->")? + 3..)?.trim_start();
    }
    let full_message = content
        .strip_prefix("<msg")
        .is_some_and(|rest| rest.starts_with('>') || rest.starts_with(char::is_whitespace));
    let standalone = content
        .strip_prefix("<appmsg")
        .is_some_and(|rest| rest.starts_with('>') || rest.starts_with(char::is_whitespace));
    let preview = if full_message {
        inspect(content, true)?
    } else if standalone {
        // Use the real envelope even when the bytes contain trailing sibling metadata.
        inspect(&format!("<msg>{content}</msg>"), true)?
    } else {
        return None;
    };
    preview.transcript.as_ref()?;
    Some(preview)
}

#[cfg(test)]
#[path = "forwarded_tests.rs"]
mod tests;

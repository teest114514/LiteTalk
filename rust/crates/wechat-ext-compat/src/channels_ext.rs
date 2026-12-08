//! Channels `finderFeed` extraction helper built on upstream `ChannelsPost`.

use wechat_protocol::ChannelsPost;

/// Select a single-video post from a received `finderFeed` XML node.
pub fn from_video_feed(finder: roxmltree::Node<'_, '_>) -> Option<ChannelsPost> {
    fn child<'a, 'input>(
        node: roxmltree::Node<'a, 'input>,
        name: &str,
    ) -> Option<roxmltree::Node<'a, 'input>> {
        let mut found = node
            .children()
            .filter(|node| node.is_element() && node.tag_name().name() == name);
        let first = found.next()?;
        (found.next().is_none() && first.tag_name().namespace().is_none()).then_some(first)
    }
    fn field(node: roxmltree::Node<'_, '_>, name: &str, max: usize) -> Option<String> {
        let leaf = child(node, name)?;
        if leaf.children().any(|node| node.is_element()) {
            return None;
        }
        let contents: String = leaf
            .children()
            .filter(|n| n.is_text())
            .filter_map(|n| n.text())
            .collect();
        let value = contents.trim();
        (!value.is_empty() && value.len() <= max && !value.chars().any(char::is_control))
            .then(|| value.to_owned())
    }
    if !finder.is_element()
        || finder.tag_name().namespace().is_some()
        || finder.tag_name().name() != "finderFeed"
    {
        return None;
    }
    let media = child(child(finder, "mediaList")?, "media")?;
    if field(finder, "feedType", 20)?.parse::<u64>().ok()? != 4
        || field(finder, "mediaCount", 20)?.parse::<u64>().ok()? != 1
        || field(media, "mediaType", 20)?.parse::<u64>().ok()? != 4
    {
        return None;
    }
    let id = field(finder, "objectId", 20)?;
    let object_id = id.parse::<u64>().ok()?;
    if object_id == 0 || object_id.to_string() != id {
        return None;
    }
    let post = ChannelsPost {
        object_id,
        nonce: field(finder, "objectNonceId", 256)?,
    };
    post.nonce_number().ok()?;
    Some(post)
}

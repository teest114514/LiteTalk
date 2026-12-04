//! Keep the iOS display sort in step with wechat-core/contact_sort without linking
//! the daemon or its profile database into the app.
use pinyin::ToPinyin;

fn non_empty(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|text| !text.is_empty())
}

/// Fold common accented Latin letters to their base lowercase ASCII letter so
/// names like `Élodie` or `Ümit` sort in `E`/`U` rather than `#`.
fn fold_latin_base(ch: char) -> Option<char> {
    match ch {
        'À'..='Å' | 'à'..='å' | 'Ā'..='ą' => Some('a'),
        'Ç' | 'ç' | 'Ć'..='č' => Some('c'),
        'Ð' | 'ð' | 'Ď'..='đ' => Some('d'),
        'È'..='Ë' | 'è'..='ë' | 'Ē'..='ě' => Some('e'),
        'Ĝ'..='ģ' => Some('g'),
        'Ĥ'..='ħ' => Some('h'),
        'Ì'..='Ï' | 'ì'..='ï' | 'Ĩ'..='ı' => Some('i'),
        'Ĵ' | 'ĵ' => Some('j'),
        'Ķ'..='ĸ' => Some('k'),
        'Ĺ'..='ł' => Some('l'),
        'Ñ' | 'ñ' | 'Ń'..='ň' => Some('n'),
        'Ò'..='Ö' | 'Ø' | 'ò'..='ö' | 'ø' | 'Ō'..='ő' => Some('o'),
        'Ŕ'..='ř' => Some('r'),
        'Ś'..='š' => Some('s'),
        'Ţ'..='ŧ' => Some('t'),
        'Ù'..='Ü' | 'ù'..='ü' | 'Ũ'..='ű' => Some('u'),
        'Ŵ' | 'ŵ' => Some('w'),
        'Ý' | 'ý' | 'ÿ' | 'Ŷ'..='Ÿ' => Some('y'),
        'Ź'..='ž' => Some('z'),
        _ => None,
    }
}

/// Convert either a server-supplied pinyin value or display text into a
/// space-stripped, lowercase sort string whose leading byte determines bucket.
fn normalize_primary(stored_pinyin: Option<&str>, fallback_text: &str) -> (u8, String) {
    let source = non_empty(stored_pinyin).unwrap_or_else(|| fallback_text.trim());
    let mut primary = String::with_capacity(source.len());
    for ch in source.chars() {
        if let Some(py) = ch.to_pinyin() {
            primary.push_str(py.plain());
        } else if ch.is_whitespace() {
            continue;
        } else if let Some(base) = fold_latin_base(ch) {
            primary.push(base);
        } else if ch.is_ascii() {
            primary.push(ch.to_ascii_lowercase());
        } else {
            for lower in ch.to_lowercase() {
                primary.push(lower);
            }
        }
    }
    let bucket = if primary
        .bytes()
        .next()
        .is_some_and(|b| b.is_ascii_lowercase())
    {
        0
    } else {
        1
    };
    (bucket, primary)
}

/// Return a bytewise-comparable bucket byte followed by the normalized UTF-8 primary key.
/// Input is an authenticated stored pronunciation if present, otherwise the display source.
/// # Safety
/// Non-null input/output pointers must be valid for the supplied byte lengths.
#[no_mangle]
pub unsafe extern "C" fn xm_contact_sort_primary(
    input: *const u8,
    len: usize,
    output: *mut u8,
    capacity: usize,
) -> usize {
    if input.is_null() || !(1..=512).contains(&len) {
        return 0;
    }
    let Ok(text) = std::str::from_utf8(unsafe { std::slice::from_raw_parts(input, len) }) else {
        return 0;
    };
    let (bucket, primary) = normalize_primary(None, text);
    let mut bytes = Vec::with_capacity(1 + primary.len());
    bytes.push(bucket);
    bytes.extend_from_slice(primary.as_bytes());
    unsafe { crate::export(Some(bytes), output, capacity) }
}

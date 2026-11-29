use std::ops::Range;

#[derive(Debug, Clone, PartialEq, Eq)]
enum HtmlTokenKind {
    Text,
    StartTag { name: String, self_closing: bool },
    EndTag { name: String },
    Comment,
    RawText,
    Declaration,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct HtmlToken {
    kind: HtmlTokenKind,
    range: Range<usize>,
}

#[derive(Debug, Clone, Copy)]
enum AttributeScanState {
    BeforeName,
    Name,
    AfterName,
    BeforeValue,
    UnquotedValue,
    QuotedValue(u8),
    SelfClosing,
}

fn is_native_first_tag(name: &str) -> bool {
    matches!(
        name,
        "img"
            | "video"
            | "svg"
            | "details"
            | "summary"
            | "br"
            | "script"
            | "style"
            | "link"
            | "meta"
            | "base"
            | "title"
            | "template"
            | "noscript"
            | "iframe"
            | "object"
            | "embed"
            | "head"
            | "html"
            | "body"
    )
}

fn is_void_element(name: &str) -> bool {
    matches!(
        name,
        "area"
            | "base"
            | "br"
            | "col"
            | "embed"
            | "hr"
            | "img"
            | "input"
            | "link"
            | "meta"
            | "param"
            | "source"
            | "track"
            | "wbr"
            | "keygen"
    )
}

fn is_optional_end_element(name: &str) -> bool {
    matches!(
        name,
        "p" | "li"
            | "dt"
            | "dd"
            | "tr"
            | "td"
            | "th"
            | "thead"
            | "tbody"
            | "tfoot"
            | "option"
            | "optgroup"
            | "colgroup"
            | "caption"
            | "rt"
            | "rp"
            | "rb"
            | "rtc"
    )
}

fn is_raw_text_element(name: &str) -> bool {
    matches!(
        name,
        "script" | "style" | "textarea" | "title" | "xmp" | "iframe" | "noembed" | "noframes"
    )
}

fn is_foreign_root_element(name: &str) -> bool {
    matches!(name, "svg" | "math")
}

const fn is_html_whitespace(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | b'\r' | 0x0C)
}

const fn is_tag_name_byte(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b':' | b'_')
}

/// Port of `HTMLBlockMarkup.rendersInWebView(_:)`: true when a CommonMark HTML block starts
/// with a non-native start tag and every element it opens is closed (or has an optional end tag)
/// inside the block.
#[must_use]
pub fn html_block_renders_in_webview(source: &str) -> bool {
    let bytes = source.as_bytes();
    let tokens = tokenize_html_block(bytes);
    let Some(first) = tokens.iter().find(|tok| {
        !(tok.kind == HtmlTokenKind::Text
            && bytes[tok.range.clone()]
                .iter()
                .copied()
                .all(is_html_whitespace))
    }) else {
        return false;
    };
    let HtmlTokenKind::StartTag { ref name, .. } = first.kind else {
        return false;
    };
    if is_native_first_tag(name) {
        return false;
    }
    is_self_contained(&tokens)
}

fn closes_immediately(name: &str, self_closing: bool, foreign_depth: usize) -> bool {
    if is_void_element(name) {
        return true;
    }
    self_closing && (foreign_depth > 0 || is_foreign_root_element(name))
}

fn is_self_contained(tokens: &[HtmlToken]) -> bool {
    let mut stack: Vec<&str> = Vec::new();
    let mut foreign_depth = 0usize;
    for token in tokens {
        match &token.kind {
            HtmlTokenKind::StartTag { name, self_closing } => {
                if closes_immediately(name, *self_closing, foreign_depth) {
                    continue;
                }
                stack.push(name.as_str());
                if is_foreign_root_element(name) {
                    foreign_depth += 1;
                }
            }
            HtmlTokenKind::EndTag { name } => {
                if let Some(idx) = stack.iter().rposition(|&open| open == name.as_str()) {
                    for &removed in &stack[idx..] {
                        if is_foreign_root_element(removed) {
                            foreign_depth = foreign_depth.saturating_sub(1);
                        }
                    }
                    stack.truncate(idx);
                } else if name != "p" && name != "br" {
                    return false;
                }
            }
            HtmlTokenKind::Text
            | HtmlTokenKind::Comment
            | HtmlTokenKind::RawText
            | HtmlTokenKind::Declaration => {}
        }
    }
    stack.into_iter().all(is_optional_end_element)
}

fn tokenize_html_block(bytes: &[u8]) -> Vec<HtmlToken> {
    let mut tokens = Vec::new();
    let mut index = 0usize;
    let mut text_start = 0usize;
    let count = bytes.len();

    while index < count {
        let Some(markup) = (bytes[index] == b'<')
            .then(|| scan_markup(bytes, index))
            .flatten()
        else {
            index += 1;
            continue;
        };
        if index > text_start {
            tokens.push(HtmlToken {
                kind: HtmlTokenKind::Text,
                range: text_start..index,
            });
        }
        let next_idx = markup.range.end;
        let raw_name = match &markup.kind {
            HtmlTokenKind::StartTag {
                name,
                self_closing: false,
            } if is_raw_text_element(name) => Some(name.clone()),
            _ => None,
        };
        tokens.push(markup);
        index = next_idx;
        if let Some(name) = raw_name {
            let close = find_end_tag(bytes, name.as_bytes(), index).unwrap_or(count);
            if close > index {
                tokens.push(HtmlToken {
                    kind: HtmlTokenKind::RawText,
                    range: index..close,
                });
            }
            index = close;
        }
        text_start = index;
    }
    if count > text_start {
        tokens.push(HtmlToken {
            kind: HtmlTokenKind::Text,
            range: text_start..count,
        });
    }
    tokens
}

fn scan_markup(bytes: &[u8], start: usize) -> Option<HtmlToken> {
    let count = bytes.len();
    let &next = bytes.get(start + 1)?;
    if next == b'!' && bytes.get(start + 2..start + 4) == Some(b"--") {
        let mut idx = start + 4;
        while idx + 2 < count {
            if &bytes[idx..idx + 3] == b"-->" {
                return Some(HtmlToken {
                    kind: HtmlTokenKind::Comment,
                    range: start..(idx + 3),
                });
            }
            idx += 1;
        }
        return Some(HtmlToken {
            kind: HtmlTokenKind::Comment,
            range: start..count,
        });
    }
    if next == b'!' || next == b'?' {
        let end = bytes[start + 2..]
            .iter()
            .position(|&b| b == b'>')
            .map_or(count, |rel| start + 2 + rel + 1);
        return Some(HtmlToken {
            kind: HtmlTokenKind::Declaration,
            range: start..end,
        });
    }
    if next == b'/' {
        let &first_ch = bytes.get(start + 2)?;
        if !first_ch.is_ascii_alphabetic() {
            return None;
        }
        let mut name_end = start + 2;
        while name_end < count && is_tag_name_byte(bytes[name_end]) {
            name_end += 1;
        }
        let close_rel = bytes[name_end..].iter().position(|&b| b == b'>')?;
        let name = String::from_utf8_lossy(&bytes[start + 2..name_end]).to_ascii_lowercase();
        return Some(HtmlToken {
            kind: HtmlTokenKind::EndTag { name },
            range: start..(name_end + close_rel + 1),
        });
    }
    if !next.is_ascii_alphabetic() {
        return None;
    }
    scan_start_tag(bytes, start)
}

fn scan_start_tag(bytes: &[u8], start: usize) -> Option<HtmlToken> {
    let count = bytes.len();
    let mut name_end = start + 1;
    while name_end < count && is_tag_name_byte(bytes[name_end]) {
        name_end += 1;
    }
    let name = String::from_utf8_lossy(&bytes[start + 1..name_end]).to_ascii_lowercase();
    let mut index = name_end;
    let mut state = AttributeScanState::BeforeName;
    while index < count {
        let b = bytes[index];
        match step_attr_scan(state, b) {
            AttrStep::State(next_state) => state = next_state,
            AttrStep::RetryBeforeName => {
                state = AttributeScanState::BeforeName;
                continue;
            }
            AttrStep::Finish(self_closing) => {
                return Some(HtmlToken {
                    kind: HtmlTokenKind::StartTag { name, self_closing },
                    range: start..(index + 1),
                });
            }
        }
        index += 1;
    }
    None
}

enum AttrStep {
    State(AttributeScanState),
    RetryBeforeName,
    Finish(bool),
}

fn step_attr_scan(state: AttributeScanState, b: u8) -> AttrStep {
    use AttributeScanState::{
        AfterName, BeforeName, BeforeValue, Name, QuotedValue, SelfClosing, UnquotedValue,
    };
    match state {
        BeforeName if is_html_whitespace(b) => AttrStep::State(BeforeName),
        BeforeName if b == b'/' => AttrStep::State(SelfClosing),
        BeforeName if b == b'>' => AttrStep::Finish(false),
        BeforeName => AttrStep::State(Name),
        Name if is_html_whitespace(b) => AttrStep::State(AfterName),
        Name if b == b'/' => AttrStep::State(SelfClosing),
        Name if b == b'=' => AttrStep::State(BeforeValue),
        Name if b == b'>' => AttrStep::Finish(false),
        Name => AttrStep::State(Name),
        AfterName if is_html_whitespace(b) => AttrStep::State(AfterName),
        AfterName if b == b'/' => AttrStep::State(SelfClosing),
        AfterName if b == b'=' => AttrStep::State(BeforeValue),
        AfterName if b == b'>' => AttrStep::Finish(false),
        AfterName => AttrStep::State(Name),
        BeforeValue if is_html_whitespace(b) => AttrStep::State(BeforeValue),
        BeforeValue if b == b'"' || b == b'\'' => AttrStep::State(QuotedValue(b)),
        BeforeValue if b == b'>' => AttrStep::Finish(false),
        BeforeValue => AttrStep::State(UnquotedValue),
        UnquotedValue if is_html_whitespace(b) => AttrStep::State(BeforeName),
        UnquotedValue if b == b'>' => AttrStep::Finish(false),
        UnquotedValue => AttrStep::State(UnquotedValue),
        QuotedValue(q) if b == q => AttrStep::State(BeforeName),
        QuotedValue(q) => AttrStep::State(QuotedValue(q)),
        SelfClosing if b == b'>' => AttrStep::Finish(true),
        SelfClosing => AttrStep::RetryBeforeName,
    }
}

fn find_end_tag(bytes: &[u8], lower_name: &[u8], from: usize) -> Option<usize> {
    let mut idx = from;
    while idx + 2 + lower_name.len() <= bytes.len() {
        if bytes[idx] == b'<'
            && bytes[idx + 1] == b'/'
            && bytes[idx + 2..idx + 2 + lower_name.len()].eq_ignore_ascii_case(lower_name)
        {
            let after = idx + 2 + lower_name.len();
            if after >= bytes.len() || !is_tag_name_byte(bytes[after]) {
                return Some(idx);
            }
        }
        idx += 1;
    }
    None
}

//! Line ranges of YAML front matter and XWiki macro groups, which Folio renders as web view
//! blocks instead of Markdown prose.

use super::line_index::LineIndex;

/// One claimed block: inclusive 1-based start and end lines.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WikiBlockLines {
    pub start_line: u32,
    pub end_line: u32,
}

/// Finds front matter at the top of the document and every run of lines that starts with an
/// XWiki macro (`{{name …/}}`, or `{{name …}}` through its `{{/name}}`). Lines in
/// `code_or_html_mask` are never claimed.
#[must_use]
pub fn scan_wiki_blocks(
    markdown: &str,
    line_index: &LineIndex,
    code_or_html_mask: &[bool],
) -> Vec<WikiBlockLines> {
    let total = line_index.line_count() as u32;
    let line_text = |ln: u32| -> Option<&str> {
        let info = line_index.line(ln)?;
        if info.over_max_len {
            return None;
        }
        Some(&markdown[info.content_byte_range.clone()])
    };
    let masked = |ln: u32| code_or_html_mask.get(ln as usize).copied().unwrap_or(false);

    let mut blocks = Vec::new();
    let mut ln = 1u32;
    if let Some(end_line) = front_matter_end(total, &line_text) {
        blocks.push(WikiBlockLines {
            start_line: 1,
            end_line,
        });
        ln = end_line + 1;
    }
    while ln <= total {
        if masked(ln) {
            ln += 1;
            continue;
        }
        let Some(text) = line_text(ln) else {
            ln += 1;
            continue;
        };
        let Some(end_line) = macro_group_end(ln, text.trim_start(), total, &line_text) else {
            ln += 1;
            continue;
        };
        if (ln..=end_line).any(masked) {
            ln += 1;
            continue;
        }
        blocks.push(WikiBlockLines {
            start_line: ln,
            end_line,
        });
        ln = end_line + 1;
    }
    blocks
}

/// The closing line of front matter that opens the document: `---`, at least one `key:` line,
/// then `---` or `...`.
fn front_matter_end<'a>(total: u32, line_text: &impl Fn(u32) -> Option<&'a str>) -> Option<u32> {
    if line_text(1)?.trim_end() != "---" {
        return None;
    }
    let first = line_text(2)?;
    if !is_yaml_key_line(first) {
        return None;
    }
    (3..=total).find(|&ln| line_text(ln).is_some_and(|t| matches!(t.trim_end(), "---" | "...")))
}

fn is_yaml_key_line(line: &str) -> bool {
    let Some(colon) = line.find(':') else {
        return false;
    };
    let key = &line[..colon];
    !key.is_empty()
        && key
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        && line[colon + 1..]
            .chars()
            .next()
            .is_none_or(|c| c.is_whitespace())
}

/// The last line of the macro group that starts `first` (already trimmed), or `None` when the
/// line does not start with a macro or a container macro is never closed.
fn macro_group_end<'a>(
    start_line: u32,
    first: &str,
    total: u32,
    line_text: &impl Fn(u32) -> Option<&'a str>,
) -> Option<u32> {
    let head = parse_macro_head(first)?;
    if head.self_closing {
        return Some(start_line);
    }
    let close = format!("{{{{/{}}}}}", head.name);
    let open = format!("{{{{{}", head.name);
    let mut depth = 0usize;
    let mut rest = &first[head.len..];
    let mut ln = start_line;
    loop {
        depth += count_container_opens(rest, &open, head.name);
        let mut cursor = rest;
        while let Some(pos) = cursor.find(&close) {
            if depth == 0 {
                return Some(ln);
            }
            depth -= 1;
            cursor = &cursor[pos + close.len()..];
        }
        ln += 1;
        if ln > total {
            return None;
        }
        rest = line_text(ln).unwrap_or("");
    }
}

/// Opens of the same container macro in `text`, excluding self-closing ones.
fn count_container_opens(text: &str, open: &str, target_name: &str) -> usize {
    let mut count = 0;
    let mut cursor = text;
    while let Some(pos) = cursor.find(open) {
        let tail = &cursor[pos..];
        match parse_macro_head(tail) {
            Some(head) if head.name == target_name && !head.self_closing => {
                count += 1;
                cursor = &tail[head.len..];
            }
            Some(head) => cursor = &tail[head.len..],
            None => cursor = &tail[open.len()..],
        }
    }
    count
}

struct MacroHead<'a> {
    name: &'a str,
    self_closing: bool,
    /// Bytes from `{{` through the closing `}}`.
    len: usize,
}

/// Parses `{{name params}}` or `{{name params/}}` at the start of `text`. Quoted parameter
/// values may contain `}}`.
fn parse_macro_head(text: &str) -> Option<MacroHead<'_>> {
    let body = text.strip_prefix("{{")?;
    let name_len = body
        .bytes()
        .take_while(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
        .count();
    if name_len == 0 || !body.as_bytes()[0].is_ascii_alphabetic() {
        return None;
    }
    let name = &body[..name_len];
    let bytes = body.as_bytes();
    let mut index = name_len;
    if !matches!(bytes.get(index), Some(b' ' | b'\t' | b'/' | b'}')) {
        return None;
    }
    let mut quote: Option<u8> = None;
    while index < bytes.len() {
        let b = bytes[index];
        if let Some(q) = quote {
            if b == b'\\' {
                index += 2;
                continue;
            }
            if b == q {
                quote = None;
            }
        } else if b == b'"' || b == b'\'' {
            quote = Some(b);
        } else if body[index..].starts_with("/}}") {
            return Some(MacroHead {
                name,
                self_closing: true,
                len: 2 + index + 3,
            });
        } else if body[index..].starts_with("}}") {
            return Some(MacroHead {
                name,
                self_closing: false,
                len: 2 + index + 2,
            });
        }
        index += 1;
    }
    None
}

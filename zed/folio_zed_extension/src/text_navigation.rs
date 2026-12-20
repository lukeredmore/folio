use folio_engine::markdown::{snap_boundary_left, snap_boundary_right, word_span_at};
use std::ops::Range;

/// Snap `offset` left to the nearest valid UTF-8 character boundary in `source`.
#[must_use]
pub fn snap_char_boundary_left(source: &str, offset: usize) -> usize {
    snap_boundary_left(source, offset)
}

/// Snap `offset` right to the nearest valid UTF-8 character boundary in `source`.
#[must_use]
pub fn snap_char_boundary_right(source: &str, offset: usize) -> usize {
    snap_boundary_right(source, offset)
}

/// Find the alphanumeric/underscore word range `(start, end)` surrounding `offset`.
#[must_use]
pub fn word_range_at(source: &str, offset: usize) -> Option<(usize, usize)> {
    if source.is_empty() || offset > source.len() {
        return None;
    }
    word_span_at(source, snap_boundary_left(source, offset), "")
}

/// Compute the previous word boundary before `cursor` (for `Alt+Left` / `Alt+Backspace`).
#[must_use]
pub fn prev_word_boundary(source: &str, cursor: usize) -> usize {
    let cursor = snap_char_boundary_left(source, cursor);
    if cursor == 0 {
        return 0;
    }
    let is_word = |c: char| c.is_alphanumeric() || c == '_';
    let mut idx = cursor;
    for (pos, ch) in source[..cursor].char_indices().rev() {
        if ch == '\n' {
            return if idx == cursor { pos } else { idx };
        }
        if !ch.is_whitespace() {
            idx = pos + ch.len_utf8();
            break;
        }
        idx = pos;
    }
    let prev_ch = source[..idx].chars().next_back();
    let target_is_word = prev_ch.is_some_and(is_word);
    for (pos, ch) in source[..idx].char_indices().rev() {
        if ch.is_whitespace() || is_word(ch) != target_is_word {
            return pos + ch.len_utf8();
        }
    }
    0
}

/// Compute the next word boundary after `cursor` (for `Alt+Right`).
#[must_use]
pub fn next_word_boundary(source: &str, cursor: usize) -> usize {
    let len = source.len();
    let cursor = snap_char_boundary_left(source, cursor);
    if cursor >= len {
        return len;
    }
    let is_word = |c: char| c.is_alphanumeric() || c == '_';
    let mut idx = cursor;
    for (rel, ch) in source[cursor..].char_indices() {
        let pos = cursor + rel;
        if ch == '\n' {
            return if idx == cursor { pos + 1 } else { pos };
        }
        if !ch.is_whitespace() {
            idx = pos;
            break;
        }
        idx = pos + ch.len_utf8();
    }
    if idx >= len {
        return len;
    }
    let first_ch = source[idx..].chars().next();
    let target_is_word = first_ch.is_some_and(is_word);
    for (rel, ch) in source[idx..].char_indices() {
        let pos = idx + rel;
        if ch.is_whitespace() || is_word(ch) != target_is_word {
            return pos;
        }
    }
    len
}

/// Locate the opening and closing backtick delimiter byte ranges around an inline code span's content range.
#[must_use]
pub fn surrounding_code_span_delimiters(
    source: &str,
    content_range: &Range<usize>,
) -> Option<(Range<usize>, Range<usize>)> {
    let bytes = source.as_bytes();
    if content_range.start > content_range.end || content_range.end > bytes.len() {
        return None;
    }

    let block_start = source[..content_range.start]
        .rfind("\n\n")
        .or_else(|| source[..content_range.start].rfind("\r\n\r\n"))
        .map_or(0, |idx| idx + 2);
    let block_end = source[content_range.end..]
        .find("\n\n")
        .or_else(|| source[content_range.end..].find("\r\n\r\n"))
        .map_or(bytes.len(), |rel| content_range.end + rel);

    let mut i = block_start;
    while i < block_end {
        if bytes[i] != b'`' {
            i += 1;
            continue;
        }
        let open_start = i;
        while i < block_end && bytes[i] == b'`' {
            i += 1;
        }
        let open_end = i;
        let tick_len = open_end - open_start;

        let mut j = open_end;
        let mut matched_close: Option<Range<usize>> = None;
        while j < block_end {
            if bytes[j] != b'`' {
                j += 1;
                continue;
            }
            let close_start = j;
            while j < block_end && bytes[j] == b'`' {
                j += 1;
            }
            if j - close_start == tick_len {
                matched_close = Some(close_start..j);
                break;
            }
        }

        if let Some(close_range) = matched_close {
            if open_end <= content_range.start && content_range.end <= close_range.start {
                return Some((open_start..open_end, close_range));
            }
            i = close_range.end;
        } else {
            i = open_end;
        }
    }

    None
}

/// Percent-decode a URL/data-URI payload string (`%XX` hex sequences).
#[must_use]
pub fn percent_decode_str(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                if let Ok(byte) = u8::try_from((hi << 4) | lo) {
                    out.push(byte);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_string())
}

/// Extract an HTML attribute value (quoted or unquoted) from a raw HTML tag string.
#[must_use]
pub fn extract_html_attr(tag: &str, attr_name: &str) -> Option<String> {
    folio_engine::markdown::extract_xml_attr(tag, attr_name).map(str::to_string)
}

pub(crate) fn vertical_or_horizontal_cursor(
    source: &str,
    sel: &Range<usize>,
    cursor: usize,
    key: &str,
    shift: bool,
) -> usize {
    let len = source.len();
    match key {
        "left" => {
            if !shift && sel.start < sel.end {
                sel.start
            } else if cursor > 0 {
                source[..cursor]
                    .char_indices()
                    .next_back()
                    .map_or(0, |(idx, _)| idx)
            } else {
                0
            }
        }
        "right" => {
            if !shift && sel.start < sel.end {
                sel.end
            } else if cursor < len {
                source[cursor..]
                    .chars()
                    .next()
                    .map_or(len, |ch| cursor + ch.len_utf8())
            } else {
                len
            }
        }
        "up" => move_cursor_vertical(source, cursor, true),
        "down" => move_cursor_vertical(source, cursor, false),
        "home" => source[..cursor].rfind('\n').map_or(0, |idx| idx + 1),
        "end" => {
            let raw_end = source[cursor..].find('\n').map_or(len, |rel| cursor + rel);
            if raw_end > cursor && source.as_bytes().get(raw_end - 1) == Some(&b'\r') {
                raw_end - 1
            } else {
                raw_end
            }
        }
        _ => cursor,
    }
}

fn move_cursor_vertical(source: &str, cursor: usize, up: bool) -> usize {
    let len = source.len();
    let line_start = source[..cursor].rfind('\n').map_or(0, |idx| idx + 1);
    let char_col = source[line_start..cursor].chars().count();
    let (target_line_start, raw_target_end) = if up {
        if line_start == 0 {
            return 0;
        }
        let prev_end = line_start - 1;
        let prev_start = source[..prev_end].rfind('\n').map_or(0, |idx| idx + 1);
        (prev_start, prev_end)
    } else {
        let line_end = source[cursor..].find('\n').map_or(len, |rel| cursor + rel);
        if line_end >= len {
            return len;
        }
        let next_start = line_end + 1;
        let next_end = source[next_start..]
            .find('\n')
            .map_or(len, |rel| next_start + rel);
        (next_start, next_end)
    };
    let target_slice = source[target_line_start..raw_target_end].trim_end_matches('\r');
    let byte_in_target = target_slice
        .char_indices()
        .nth(char_col)
        .map_or(target_slice.len(), |(idx, _)| idx);
    target_line_start + byte_in_target
}

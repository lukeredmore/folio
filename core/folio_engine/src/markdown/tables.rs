use std::borrow::Cow;
use std::ops::Range;

use super::line_index::LineIndex;
use super::syntax::{SyntaxTableCell, SyntaxTableRow, TableColumnAlignment};

/// Splits a GFM table row into cell strings, respecting:
/// - escaped pipes `\|`
/// - pipes inside inline code spans (`` `a | b` ``)
/// - pipes inside inline math spans (`$|x|$`)
#[must_use]
pub fn split_gfm_table_cells(row: &str) -> Vec<String> {
    let trimmed = row.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let parsed = parse_table_row_spans(row, 0, row.len(), 1, (false, false, 0));
    parsed.column_texts()
}

pub(crate) fn parse_table_row_spans(
    content_line: &str,
    line_start_byte: usize,
    line_end_byte: usize,
    line_number: u32,
    flags: (bool, bool, u32),
) -> SyntaxTableRow {
    let (is_header, is_separator, body_row_index) = flags;
    let content_end_byte = line_start_byte + content_line.len();
    let bytes = content_line.as_bytes();
    let ws_lead = bytes.iter().take_while(|b| b.is_ascii_whitespace()).count();
    let ws_trail = content_line.len()
        - content_line
            .trim_end_matches(|c: char| c.is_ascii_whitespace())
            .len();
    let trim_end = content_line.len().saturating_sub(ws_trail).max(ws_lead);

    if ws_lead >= trim_end {
        return SyntaxTableRow {
            line_number,
            line_bytes: line_start_byte..line_end_byte,
            content_bytes: line_start_byte..content_end_byte,
            is_header,
            is_separator,
            body_row_index,
            closing_pipe_bytes: None,
            cells: Vec::new(),
        };
    }

    let has_open_pipe = bytes[ws_lead] == b'|';
    let inner_start = ws_lead + usize::from(has_open_pipe);
    let has_close_pipe = trim_end > inner_start
        && bytes[trim_end - 1] == b'|'
        && is_unescaped_at(bytes, inner_start, trim_end - 1);
    let inner_end = trim_end - usize::from(has_close_pipe);
    let closing_pipe_bytes = if has_close_pipe {
        Some((line_start_byte + trim_end - 1)..content_end_byte)
    } else if ws_trail > 0 {
        Some((line_start_byte + trim_end)..content_end_byte)
    } else {
        None
    };

    let pipe_indices = find_unescaped_cell_pipes(&content_line[inner_start..inner_end]);
    let mut cells = Vec::with_capacity(pipe_indices.len() + 1);
    let mut seg_start = inner_start;
    let mut delim_open = 0usize;

    for rel_pipe in pipe_indices {
        let pipe_pos = inner_start + rel_pipe;
        cells.push(build_table_cell(
            content_line,
            line_start_byte,
            delim_open,
            seg_start,
            pipe_pos,
        ));
        delim_open = pipe_pos;
        seg_start = pipe_pos + 1;
    }
    cells.push(build_table_cell(
        content_line,
        line_start_byte,
        delim_open,
        seg_start,
        inner_end,
    ));

    SyntaxTableRow {
        line_number,
        line_bytes: line_start_byte..line_end_byte,
        content_bytes: line_start_byte..content_end_byte,
        is_header,
        is_separator,
        body_row_index,
        closing_pipe_bytes,
        cells,
    }
}

fn build_table_cell(
    content_line: &str,
    line_start_byte: usize,
    delim_open: usize,
    seg_start: usize,
    seg_end: usize,
) -> SyntaxTableCell {
    let seg = &content_line[seg_start..seg_end];
    let lead_ws = seg.len() - seg.trim_start().len();
    let trimmed = seg[lead_ws..].trim_end();
    let content_start = seg_start + lead_ws;
    let content_end = content_start + trimmed.len();
    SyntaxTableCell {
        leading_delimiter_bytes: (line_start_byte + delim_open)..(line_start_byte + content_start),
        content_bytes: (line_start_byte + content_start)..(line_start_byte + content_end),
        trailing_spaces_bytes: (line_start_byte + content_end)..(line_start_byte + seg_end),
        text: unescape_table_cell(trimmed),
    }
}

fn is_unescaped_at(bytes: &[u8], start: usize, idx: usize) -> bool {
    let mut backslashes = 0usize;
    let mut k = idx;
    while k > start && bytes[k - 1] == b'\\' {
        backslashes += 1;
        k -= 1;
    }
    backslashes.is_multiple_of(2)
}

fn find_unescaped_cell_pipes(slice: &str) -> Vec<usize> {
    let sbytes = slice.as_bytes();
    let math_closers = sbytes
        .contains(&b'$')
        .then(|| inline_math_next_closers(sbytes));
    let mut pipes = Vec::new();
    let mut i = 0usize;

    while i < sbytes.len() {
        match sbytes[i] {
            b'\\' => i += 2,
            b'`' => i = skip_backtick_span(sbytes, i).unwrap_or(i + 1),
            b'$' => {
                if let Some(end) = math_closers
                    .as_deref()
                    .and_then(|closers| try_match_dollar_span(sbytes, i, closers))
                {
                    i = end;
                } else {
                    i += 1;
                }
            }
            b'|' => {
                pipes.push(i);
                i += 1;
            }
            _ => i += 1,
        }
    }
    pipes
}

pub(crate) fn skip_backtick_span(sbytes: &[u8], mut i: usize) -> Option<usize> {
    let mut tick_len = 0usize;
    while i < sbytes.len() && sbytes[i] == b'`' {
        tick_len += 1;
        i += 1;
    }
    let mut search = i;
    while search < sbytes.len() {
        if sbytes[search] == b'`' {
            let mut c_len = 0usize;
            while search < sbytes.len() && sbytes[search] == b'`' {
                c_len += 1;
                search += 1;
            }
            if c_len == tick_len {
                return Some(search);
            }
        } else {
            search += 1;
        }
    }
    None
}

pub(crate) fn inline_math_next_closers(bytes: &[u8]) -> Vec<usize> {
    let mut unescaped_dollar = vec![false; bytes.len()];
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'\\' {
            i += 2;
            continue;
        }
        if bytes[i] == b'$' {
            unescaped_dollar[i] = true;
        }
        i += 1;
    }
    let mut next = vec![usize::MAX; bytes.len() + 1];
    for idx in (0..bytes.len()).rev() {
        next[idx] = if unescaped_dollar[idx] {
            idx
        } else {
            next[idx + 1]
        };
    }
    next
}

pub(crate) fn try_match_dollar_span(
    bytes: &[u8],
    start: usize,
    closers: &[usize],
) -> Option<usize> {
    if closers.get(start).copied() != Some(start) {
        return None;
    }
    let &next_b = bytes.get(start + 1)?;
    if next_b == b'$' || next_b.is_ascii_whitespace() {
        return None;
    }
    if start > 0 && bytes[start - 1] == b'$' {
        return None;
    }
    let close_idx = *closers.get(start + 1)?;
    if close_idx == usize::MAX || close_idx <= start + 1 {
        return None;
    }
    if bytes[close_idx - 1].is_ascii_whitespace()
        || bytes
            .get(close_idx + 1)
            .is_some_and(|b| b.is_ascii_digit() || *b == b'$')
    {
        return None;
    }
    Some(close_idx + 1)
}

pub(crate) fn unescape_table_cell(cell: &str) -> String {
    cell.replace("\\|", "|")
        .replace("<br/>", " ")
        .replace("<br />", " ")
        .replace("<br>", " ")
}

/// Checks if a line is a valid GFM table delimiter/separator row (`| :--- | :---: | ---: |`).
#[must_use]
pub fn is_gfm_table_delimiter_row(line: &str) -> bool {
    let trimmed = line.trim();
    if !trimmed.contains('-') || !is_gfm_table_candidate_line(trimmed) {
        return false;
    }
    let cells = split_gfm_table_cells(trimmed);
    if cells.is_empty() {
        return false;
    }
    cells.iter().all(|c| parse_cell_alignment(c).is_some())
}

/// Checks whether a text slice contains block-context syntax whose effect can reach past a blank
/// line (fenced code, `$$` display math, `<svg` / `</svg`, HTML block start, GFM table separator
/// row, or a document-leading `---` front-matter delimiter).
#[must_use]
pub fn has_markdown_block_context_syntax(slice: &str, starts_document: bool) -> bool {
    let lower = slice.to_ascii_lowercase();
    if lower.contains("<svg") || lower.contains("</svg") {
        return true;
    }
    for (line_idx, raw_line) in slice.split('\n').enumerate() {
        let stripped = raw_line.trim_end_matches('\r');
        let trimmed = stripped.trim();
        if trimmed.starts_with("```")
            || trimmed.starts_with("~~~")
            || trimmed.starts_with("$$")
            || trimmed.starts_with('<')
            || is_gfm_table_delimiter_row(stripped)
        {
            return true;
        }
        if starts_document && line_idx == 0 && trimmed.starts_with("---") {
            return true;
        }
    }
    false
}

pub(crate) fn parse_delimiter_alignments(line: &str) -> Vec<TableColumnAlignment> {
    split_gfm_table_cells(line)
        .iter()
        .map(|c| parse_cell_alignment(c).unwrap_or(TableColumnAlignment::None))
        .collect()
}

fn parse_cell_alignment(cell: &str) -> Option<TableColumnAlignment> {
    let s = cell.trim();
    if s.is_empty() {
        return None;
    }
    let left = s.starts_with(':');
    let right = s.ends_with(':');
    let core = s.strip_prefix(':').unwrap_or(s);
    let core = core.strip_suffix(':').unwrap_or(core);
    if core.is_empty() || !core.bytes().all(|b| b == b'-') {
        return None;
    }
    Some(match (left, right) {
        (true, true) => TableColumnAlignment::Center,
        (true, false) => TableColumnAlignment::Left,
        (false, true) => TableColumnAlignment::Right,
        (false, false) => TableColumnAlignment::None,
    })
}

/// Checks if a line can be a GFM table row (contains at least one unescaped pipe outside code/math).
#[must_use]
pub fn is_gfm_table_candidate_line(line: &str) -> bool {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return false;
    }
    if trimmed.starts_with('|') && trimmed.ends_with('|') && trimmed.len() >= 3 {
        return true;
    }
    let sbytes = trimmed.as_bytes();
    let math_closers = sbytes
        .contains(&b'$')
        .then(|| inline_math_next_closers(sbytes));
    let mut i = 0usize;
    while i < sbytes.len() {
        match sbytes[i] {
            b'\\' => i += 2,
            b'`' => i = skip_backtick_span(sbytes, i).unwrap_or(i + 1),
            b'$' => {
                if let Some(end) = math_closers
                    .as_deref()
                    .and_then(|closers| try_match_dollar_span(sbytes, i, closers))
                {
                    i = end;
                } else {
                    i += 1;
                }
            }
            b'|' => return true,
            _ => i += 1,
        }
    }
    false
}

/// Masks interior `|` bytes to `' '` ONLY inside matched backtick code spans and matched Pandoc
/// `$...$` inline math spans on table-candidate lines outside fenced code blocks, preserving
/// exact byte offsets so `cmark-gfm`'s table extension splits columns identically to Folio.
pub(crate) fn mask_table_pipes_for_cmark<'a>(
    markdown: &'a str,
    line_index: &LineIndex,
) -> Cow<'a, str> {
    let bytes = markdown.as_bytes();
    let mut mask_ranges: Vec<Range<usize>> = Vec::new();
    let mut in_fence: Option<(u8, usize)> = None;

    for info in line_index.lines() {
        let line = &markdown[info.content_byte_range.clone()];
        if let Some((f_ch, f_len)) = in_fence {
            if is_simple_closing_fence(line, f_ch, f_len) {
                in_fence = None;
            }
            continue;
        }
        if let Some((f_ch, f_len)) = detect_simple_opening_fence(line) {
            in_fence = Some((f_ch, f_len));
            continue;
        }
        let lb = line.as_bytes();
        if !lb.contains(&b'|') || !(lb.contains(&b'`') || lb.contains(&b'$')) {
            continue;
        }
        if !is_gfm_table_candidate_line(line) {
            continue;
        }
        collect_line_protected_pipe_masks(lb, info.content_byte_range.start, &mut mask_ranges);
    }

    if mask_ranges.is_empty() {
        return Cow::Borrowed(markdown);
    }
    let mut owned = bytes.to_vec();
    for range in mask_ranges {
        for b in &mut owned[range] {
            if *b == b'|' {
                *b = b' ';
            }
        }
    }
    match String::from_utf8(owned) {
        Ok(s) => Cow::Owned(s),
        Err(_) => Cow::Borrowed(markdown),
    }
}

fn collect_line_protected_pipe_masks(
    lb: &[u8],
    line_start: usize,
    mask_ranges: &mut Vec<Range<usize>>,
) {
    let math_closers = lb.contains(&b'$').then(|| inline_math_next_closers(lb));
    let mut i = 0usize;
    while i < lb.len() {
        match lb[i] {
            b'\\' => i += 2,
            b'`' => {
                if let Some(end) = skip_backtick_span(lb, i) {
                    if lb[i..end].contains(&b'|') {
                        mask_ranges.push((line_start + i)..(line_start + end));
                    }
                    i = end;
                } else {
                    i += 1;
                }
            }
            b'$' => {
                if let Some(end) = math_closers
                    .as_deref()
                    .and_then(|closers| try_match_dollar_span(lb, i, closers))
                {
                    if lb[i..end].contains(&b'|') {
                        mask_ranges.push((line_start + i)..(line_start + end));
                    }
                    i = end;
                } else {
                    i += 1;
                }
            }
            _ => i += 1,
        }
    }
}

fn detect_simple_opening_fence(line: &str) -> Option<(u8, usize)> {
    let leading = line.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 {
        return None;
    }
    let rest = &line[leading..];
    let &first = rest.as_bytes().first()?;
    if first != b'`' && first != b'~' {
        return None;
    }
    let len = rest.bytes().take_while(|&b| b == first).count();
    if len < 3 || (first == b'`' && rest[len..].contains('`')) {
        return None;
    }
    Some((first, len))
}

fn is_simple_closing_fence(line: &str, ch: u8, min_len: usize) -> bool {
    let leading = line.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 {
        return false;
    }
    let rest = &line[leading..];
    let count = rest.bytes().take_while(|&b| b == ch).count();
    count >= min_len && rest[count..].bytes().all(|b| b == b' ' || b == b'\t')
}

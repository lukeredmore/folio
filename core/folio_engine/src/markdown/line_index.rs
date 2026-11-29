use std::ops::Range;

pub const DEFAULT_MAX_STYLED_LINE_UTF16_LEN: u32 = 20_000;
const CHUNK_SHIFT: usize = 6;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Utf16Range {
    pub loc: u32,
    pub len: u32,
}

impl Utf16Range {
    #[must_use]
    pub const fn new(loc: u32, len: u32) -> Self {
        Self { loc, len }
    }

    #[must_use]
    pub const fn end(self) -> u32 {
        self.loc.saturating_add(self.len)
    }

    #[must_use]
    pub const fn is_empty(self) -> bool {
        self.len == 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LineInfo {
    pub line_number: u32,
    pub byte_range: Range<usize>,
    pub content_byte_range: Range<usize>,
    pub utf16_range: Utf16Range,
    pub content_utf16_range: Utf16Range,
    pub first_nonspace_byte: usize,
    pub indent_cols: u32,
    pub is_blank: bool,
    pub over_max_len: bool,
}

#[derive(Debug, Clone, Copy)]
struct Utf16ChunkCheckpoint {
    char_byte_start: u32,
    utf16_offset: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StrippedLinePrefix {
    pub content_start_byte: usize,
    pub partial_tab_spaces: usize,
    pub remaining_indent_cols: u32,
    pub first_nonspace_byte: usize,
    pub all_containers_matched: bool,
}

#[derive(Debug, Clone)]
pub struct LineIndex {
    text_byte_len: usize,
    total_utf16_len: u32,
    is_ascii: bool,
    lines: Vec<LineInfo>,
    chunks: Vec<Utf16ChunkCheckpoint>,
    bytes: Vec<u8>,
}

impl LineIndex {
    #[must_use]
    pub fn new(text: &str, max_styled_line_utf16_len: u32) -> Self {
        let bytes = text.as_bytes();
        let text_byte_len = bytes.len();
        let is_ascii = text.is_ascii();
        let mut chunks = Vec::with_capacity((text_byte_len >> CHUNK_SHIFT) + 2);
        let mut lines = Vec::new();

        let mut utf16_pos = 0u32;
        let mut line_start_byte = 0usize;
        let mut line_start_utf16 = 0u32;
        let mut first_nonspace: Option<usize> = None;
        let mut indent_cols = 0u32;
        let mut seen_nonspace = false;

        for (byte_idx, ch) in text.char_indices() {
            let target_chunk = byte_idx >> CHUNK_SHIFT;
            while chunks.len() <= target_chunk {
                chunks.push(Utf16ChunkCheckpoint {
                    char_byte_start: byte_idx as u32,
                    utf16_offset: utf16_pos,
                });
            }

            let ch_u16 = ch.len_utf16() as u32;
            if ch == '\n' {
                let line_end_byte = byte_idx + 1;
                let line_end_utf16 = utf16_pos + 1;
                let has_cr = byte_idx > line_start_byte && bytes[byte_idx - 1] == b'\r';
                let content_end_byte = if has_cr { byte_idx - 1 } else { byte_idx };
                let content_end_utf16 = if has_cr { utf16_pos - 1 } else { utf16_pos };
                push_line_info(
                    &mut lines,
                    line_start_byte..line_end_byte,
                    content_end_byte,
                    line_start_utf16,
                    line_end_utf16,
                    content_end_utf16,
                    (
                        first_nonspace.unwrap_or(content_end_byte),
                        indent_cols,
                        !seen_nonspace,
                        max_styled_line_utf16_len,
                    ),
                );
                line_start_byte = line_end_byte;
                line_start_utf16 = line_end_utf16;
                first_nonspace = None;
                indent_cols = 0;
                seen_nonspace = false;
            } else if !seen_nonspace {
                match ch {
                    ' ' => indent_cols += 1,
                    '\t' => indent_cols += 4 - (indent_cols % 4),
                    '\r' => {}
                    _ => {
                        seen_nonspace = true;
                        first_nonspace = Some(byte_idx);
                    }
                }
            }
            utf16_pos += ch_u16;
        }

        finalize_trailing_line(
            &mut lines,
            text_byte_len,
            utf16_pos,
            line_start_byte,
            line_start_utf16,
            (
                first_nonspace,
                indent_cols,
                seen_nonspace,
                bytes.last().copied() == Some(b'\r'),
                max_styled_line_utf16_len,
            ),
        );

        let end_chunk = text_byte_len >> CHUNK_SHIFT;
        while chunks.len() <= end_chunk {
            chunks.push(Utf16ChunkCheckpoint {
                char_byte_start: text_byte_len as u32,
                utf16_offset: utf16_pos,
            });
        }

        Self {
            text_byte_len,
            total_utf16_len: utf16_pos,
            is_ascii,
            lines,
            chunks,
            bytes: if is_ascii { Vec::new() } else { bytes.to_vec() },
        }
    }

    #[must_use]
    pub fn line_count(&self) -> usize {
        self.lines.len()
    }

    #[must_use]
    pub fn lines(&self) -> &[LineInfo] {
        &self.lines
    }

    #[must_use]
    pub fn line(&self, line_1based: u32) -> Option<&LineInfo> {
        let idx = usize::try_from(line_1based).ok()?.checked_sub(1)?;
        self.lines.get(idx)
    }

    #[must_use]
    pub fn total_utf16_len(&self) -> u32 {
        self.total_utf16_len
    }

    #[must_use]
    pub fn text_byte_len(&self) -> usize {
        self.text_byte_len
    }

    #[must_use]
    pub fn line_for_byte(&self, byte_offset: usize) -> u32 {
        if self.lines.is_empty() {
            return 1;
        }
        let clamped = byte_offset.min(self.text_byte_len);
        let idx = self
            .lines
            .partition_point(|l| l.byte_range.start <= clamped)
            .saturating_sub(1);
        self.lines[idx].line_number
    }

    /// Converts a UTF-8 byte offset to a UTF-16 code unit offset in O(1) time.
    /// Out-of-bounds offsets clamp to `total_utf16_len`, and mid-scalar UTF-8 continuation
    /// offsets snap to the start of the enclosing Unicode scalar value.
    #[must_use]
    pub fn utf8_to_utf16(&self, byte_offset: usize) -> u32 {
        if byte_offset >= self.text_byte_len {
            return self.total_utf16_len;
        }
        if self.is_ascii {
            return byte_offset as u32;
        }
        let mut target = byte_offset;
        while target > 0 && (self.bytes[target] & 0b1100_0000) == 0b1000_0000 {
            target -= 1;
        }
        let cp = self.chunks[target >> CHUNK_SHIFT];
        let mut b = cp.char_byte_start as usize;
        let mut u16_off = cp.utf16_offset;
        if b > target {
            let prev_cp = self.chunks[(target >> CHUNK_SHIFT).saturating_sub(1)];
            b = prev_cp.char_byte_start as usize;
            u16_off = prev_cp.utf16_offset;
        }
        while b < target {
            let lead = self.bytes[b];
            let (step_b, step_u16) = utf8_lead_widths(lead);
            if b + step_b > target {
                break;
            }
            b += step_b;
            u16_off += step_u16;
        }
        u16_off
    }

    #[must_use]
    pub fn byte_range_to_utf16(&self, range: Range<usize>) -> Utf16Range {
        let start = self.utf8_to_utf16(range.start);
        let end = self.utf8_to_utf16(range.end).max(start);
        Utf16Range::new(start, end - start)
    }

    /// Converts a UTF-16 code unit offset to a UTF-8 byte offset, snapping trailing
    /// UTF-16 surrogate halves back to the leading surrogate boundary.
    #[must_use]
    pub fn utf16_to_utf8(&self, utf16_offset: u32) -> usize {
        if utf16_offset >= self.total_utf16_len {
            return self.text_byte_len;
        }
        if self.is_ascii {
            return utf16_offset as usize;
        }
        let chunk_idx = self
            .chunks
            .partition_point(|cp| cp.utf16_offset <= utf16_offset)
            .saturating_sub(1);
        let cp = self.chunks[chunk_idx];
        let mut b = cp.char_byte_start as usize;
        let mut u16_off = cp.utf16_offset;
        while b < self.text_byte_len && u16_off < utf16_offset {
            let (step_b, step_u16) = utf8_lead_widths(self.bytes[b]);
            if u16_off + step_u16 > utf16_offset {
                break;
            }
            b += step_b;
            u16_off += step_u16;
        }
        b
    }
}

const fn utf8_lead_widths(lead: u8) -> (usize, u32) {
    if lead < 0x80 {
        (1, 1)
    } else if lead < 0xE0 {
        (2, 1)
    } else if lead < 0xF0 {
        (3, 1)
    } else {
        (4, 2)
    }
}

fn push_line_info(
    lines: &mut Vec<LineInfo>,
    byte_range: Range<usize>,
    content_end_byte: usize,
    line_start_utf16: u32,
    line_end_utf16: u32,
    content_end_utf16: u32,
    meta: (usize, u32, bool, u32),
) {
    let (first_nonspace_byte, indent_cols, is_blank, max_len) = meta;
    let line_number = (lines.len() + 1) as u32;
    let content_u16_len = content_end_utf16.saturating_sub(line_start_utf16);
    lines.push(LineInfo {
        line_number,
        content_byte_range: byte_range.start..content_end_byte,
        byte_range,
        utf16_range: Utf16Range::new(
            line_start_utf16,
            line_end_utf16.saturating_sub(line_start_utf16),
        ),
        content_utf16_range: Utf16Range::new(line_start_utf16, content_u16_len),
        first_nonspace_byte,
        indent_cols,
        is_blank,
        over_max_len: max_len > 0 && content_u16_len > max_len,
    });
}

fn finalize_trailing_line(
    lines: &mut Vec<LineInfo>,
    text_byte_len: usize,
    utf16_pos: u32,
    line_start_byte: usize,
    line_start_utf16: u32,
    tail: (Option<usize>, u32, bool, bool, u32),
) {
    if line_start_byte >= text_byte_len && !lines.is_empty() {
        return;
    }
    let (first_nonspace, indent_cols, seen_nonspace, ends_with_cr, max_len) = tail;
    let has_cr = ends_with_cr && text_byte_len > line_start_byte;
    let content_end_byte = if has_cr {
        text_byte_len - 1
    } else {
        text_byte_len
    };
    let content_end_utf16 = if has_cr { utf16_pos - 1 } else { utf16_pos };
    push_line_info(
        lines,
        line_start_byte..text_byte_len,
        content_end_byte,
        line_start_utf16,
        utf16_pos,
        content_end_utf16,
        (
            first_nonspace.unwrap_or(content_end_byte),
            indent_cols,
            !seen_nonspace,
            max_len,
        ),
    );
}

/// Simulates `cmark-gfm`'s container-prefix stripping (`>` markers and list-item `marker_offset + padding`
/// columns) on a single line `line_bytes` (without `\r\n`), returning the exact byte offset where
/// `add_line` begins copying into `node->content` plus any `0..=3` synthetic spaces from a partially
/// consumed tab.
#[must_use]
pub fn strip_line_containers(
    line_bytes: &[u8],
    blockquote_depth: u32,
    list_indent_cols: &[u32],
) -> StrippedLinePrefix {
    let mut offset = 0usize;
    let mut col = 0u32;
    let mut partial_tab = false;
    let mut all_containers_matched = true;

    for _ in 0..blockquote_depth {
        let (fn_off, fn_col) = scan_indent_from(line_bytes, offset, col, partial_tab);
        if fn_col.saturating_sub(col) <= 3 && line_bytes.get(fn_off) == Some(&b'>') {
            offset = fn_off + 1;
            col = fn_col + 1;
            partial_tab = false;
            if matches!(line_bytes.get(offset), Some(b' ' | b'\t')) {
                advance_cols(line_bytes, &mut offset, &mut col, &mut partial_tab, 1);
            }
        } else {
            all_containers_matched = false;
            break;
        }
    }

    if all_containers_matched {
        for &needed_cols in list_indent_cols {
            if needed_cols == 0 {
                continue;
            }
            let (fn_off, fn_col) = scan_indent_from(line_bytes, offset, col, partial_tab);
            if fn_off == line_bytes.len() {
                let avail = fn_col.saturating_sub(col).min(needed_cols);
                advance_cols(line_bytes, &mut offset, &mut col, &mut partial_tab, avail);
            } else if fn_col.saturating_sub(col) >= needed_cols {
                advance_cols(
                    line_bytes,
                    &mut offset,
                    &mut col,
                    &mut partial_tab,
                    needed_cols,
                );
            } else {
                all_containers_matched = false;
                break;
            }
        }
    }

    let (first_nonspace_byte, fn_col) = scan_indent_from(line_bytes, offset, col, partial_tab);
    let (content_start_byte, partial_tab_spaces) = if partial_tab {
        let spaces = (4 - (col % 4)) as usize;
        ((offset + 1).min(line_bytes.len()), spaces)
    } else {
        (offset, 0)
    };
    StrippedLinePrefix {
        content_start_byte,
        partial_tab_spaces,
        remaining_indent_cols: fn_col.saturating_sub(col),
        first_nonspace_byte,
        all_containers_matched,
    }
}

fn scan_indent_from(
    bytes: &[u8],
    mut offset: usize,
    mut col: u32,
    partial_tab: bool,
) -> (usize, u32) {
    if partial_tab && offset < bytes.len() {
        let chars_to_tab = 4 - (col % 4);
        col += chars_to_tab;
        offset += 1;
    }
    while offset < bytes.len() {
        match bytes[offset] {
            b' ' => {
                col += 1;
                offset += 1;
            }
            b'\t' => {
                col += 4 - (col % 4);
                offset += 1;
            }
            _ => break,
        }
    }
    (offset, col)
}

fn advance_cols(
    bytes: &[u8],
    offset: &mut usize,
    col: &mut u32,
    partial_tab: &mut bool,
    mut count: u32,
) {
    while count > 0 && *offset < bytes.len() {
        let b = bytes[*offset];
        if b == b'\t' {
            let chars_to_tab = 4 - (*col % 4);
            if *partial_tab {
                if chars_to_tab > count {
                    *col += count;
                    return;
                }
                *partial_tab = false;
                *col += chars_to_tab;
                *offset += 1;
                count -= chars_to_tab;
            } else if chars_to_tab > count {
                *partial_tab = true;
                *col += count;
                return;
            } else {
                *partial_tab = false;
                *col += chars_to_tab;
                *offset += 1;
                count -= chars_to_tab;
            }
        } else {
            *partial_tab = false;
            *offset += 1;
            *col += 1;
            count -= 1;
        }
    }
}

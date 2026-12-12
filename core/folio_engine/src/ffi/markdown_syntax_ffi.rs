use std::ffi::CStr;
use std::ops::Range;
use std::os::raw::c_char;
use std::ptr;

use super::ffi_catch_unwind;
use crate::markdown::{
    has_markdown_block_context_syntax, parse_markdown_syntax, DisplayMathLineRole,
    HtmlInlineTagKind, LineIndex, ListIndentSpec, MarkdownSyntaxDocument, ParagraphLineRecord,
    SyntaxBlock, SyntaxBlockKind, SyntaxInline, SyntaxInlineKind, SyntaxSubLine, SyntaxTableRow,
    SyntaxWhitespaceKind, Utf16Range,
};

pub const OT_UTF16_LOC_NONE: u32 = u32::MAX;

pub const OT_MD_LINE_FLAG_IS_BLANK: u32 = 1 << 0;
pub const OT_MD_LINE_FLAG_OVER_MAX_LEN: u32 = 1 << 1;
pub const OT_MD_LINE_FLAG_IN_INDENTED_CODE: u32 = 1 << 2;
pub const OT_MD_LINE_FLAG_HAS_CODE_INDENT: u32 = 1 << 3;

pub const OT_MD_SYNTAX_ATX_HEADING: u32 = 1;
pub const OT_MD_SYNTAX_SETEXT_HEADING: u32 = 2;
pub const OT_MD_SYNTAX_FENCED_CODE: u32 = 3;
pub const OT_MD_SYNTAX_INDENTED_CODE: u32 = 4;
pub const OT_MD_SYNTAX_DISPLAY_MATH: u32 = 5;
pub const OT_MD_SYNTAX_RAW_SVG_BLOCK: u32 = 6;
pub const OT_MD_SYNTAX_HTML_BLOCK: u32 = 7;
pub const OT_MD_SYNTAX_THEMATIC_BREAK: u32 = 8;
pub const OT_MD_SYNTAX_BLOCKQUOTE_LINE: u32 = 9;
pub const OT_MD_SYNTAX_LIST_ITEM_LINE: u32 = 10;
pub const OT_MD_SYNTAX_LINK_REF_DEF: u32 = 11;
pub const OT_MD_SYNTAX_PARAGRAPH_LINE: u32 = 12;
pub const OT_MD_SYNTAX_TABLE: u32 = 13;

pub const OT_MD_BLOCK_FLAG_HAS_CLOSING_DELIM: u32 = 1 << 0;
pub const OT_MD_BLOCK_FLAG_IS_SINGLE_LINE: u32 = 1 << 1;
pub const OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW: u32 = 1 << 2;
pub const OT_MD_BLOCK_FLAG_IS_ORDERED: u32 = 1 << 3;
pub const OT_MD_BLOCK_FLAG_IS_TASK: u32 = 1 << 4;
pub const OT_MD_BLOCK_FLAG_IS_CHECKED: u32 = 1 << 5;
pub const OT_MD_BLOCK_FLAG_STAR_BULLET: u32 = 1 << 6;
pub const OT_MD_BLOCK_FLAG_HAS_LIST_CONTAINER: u32 = 1 << 7;
pub const OT_MD_BLOCK_FLAG_IN_BLOCKQUOTE: u32 = 1 << 8;
pub const OT_MD_BLOCK_FLAG_HTML_BLOCK_FALLBACK: u32 = 1 << 10;

pub const OT_MD_SUBLINE_SETEXT_TITLE: u16 = 1;
pub const OT_MD_SUBLINE_FENCE_OPEN: u16 = 2;
pub const OT_MD_SUBLINE_FENCE_BODY: u16 = 3;
pub const OT_MD_SUBLINE_FENCE_CLOSE: u16 = 4;
pub const OT_MD_SUBLINE_INDENTED_CODE: u16 = 5;
pub const OT_MD_SUBLINE_MATH_SINGLE: u16 = 6;
pub const OT_MD_SUBLINE_MATH_OPEN: u16 = 7;
pub const OT_MD_SUBLINE_MATH_BODY: u16 = 8;
pub const OT_MD_SUBLINE_MATH_CLOSE: u16 = 9;
pub const OT_MD_SUBLINE_SVG_LINE: u16 = 10;
pub const OT_MD_SUBLINE_HTML_LINE: u16 = 11;

pub const OT_MD_TABLE_ROW_FLAG_HEADER: u32 = 1 << 0;
pub const OT_MD_TABLE_ROW_FLAG_SEPARATOR: u32 = 1 << 1;

pub const OT_MD_INL_CODE: u32 = 1;
pub const OT_MD_INL_MATH: u32 = 2;
pub const OT_MD_INL_ESCAPE: u32 = 3;
pub const OT_MD_INL_LINK: u32 = 4;
pub const OT_MD_INL_IMAGE: u32 = 5;
pub const OT_MD_INL_ANGLE_AUTOLINK: u32 = 6;
pub const OT_MD_INL_BARE_AUTOLINK: u32 = 7;
pub const OT_MD_INL_HTML_BR: u32 = 8;
pub const OT_MD_INL_HTML_MEDIA: u32 = 9;
pub const OT_MD_INL_HTML_PAIRED: u32 = 10;
pub const OT_MD_INL_HTML_DETAILS: u32 = 11;
pub const OT_MD_INL_EMPH: u32 = 12;
pub const OT_MD_INL_STRONG: u32 = 13;
pub const OT_MD_INL_STRONG_EMPH: u32 = 14;
pub const OT_MD_INL_STRIKETHROUGH: u32 = 15;
pub const OT_MD_INL_HIGHLIGHT: u32 = 16;
pub const OT_MD_INL_HTML_SVG: u32 = 17;

pub const OT_MD_HTML_TAG_NONE: u32 = 0;
pub const OT_MD_HTML_TAG_KBD: u32 = 1;
pub const OT_MD_HTML_TAG_UNDERLINE: u32 = 2;
pub const OT_MD_HTML_TAG_STRIKETHROUGH: u32 = 3;
pub const OT_MD_HTML_TAG_MARK: u32 = 4;
pub const OT_MD_HTML_TAG_SUPERSCRIPT: u32 = 5;
pub const OT_MD_HTML_TAG_SUBSCRIPT: u32 = 6;
pub const OT_MD_HTML_TAG_BOLD: u32 = 7;
pub const OT_MD_HTML_TAG_ITALIC: u32 = 8;
pub const OT_MD_HTML_TAG_CODE: u32 = 9;
pub const OT_MD_HTML_TAG_DETAILS: u32 = 10;
pub const OT_MD_HTML_TAG_SUMMARY: u32 = 11;
pub const OT_MD_HTML_TAG_SPAN: u32 = 12;

pub const OT_MD_INL_HTML_SUBTYPE_MASK: u32 = 0xFF;
pub const OT_MD_INL_FLAG_IS_VIDEO: u32 = 1 << 8;
pub const OT_MD_INL_FLAG_IS_REFERENCE: u32 = 1 << 9;
pub const OT_MD_INL_FLAG_IS_ANCHOR_IMAGE: u32 = 1 << 10;
pub const OT_MD_INL_FLAG_SPACE_STRIPPED: u32 = 1 << 11;
pub const OT_MD_INL_FLAG_IN_TABLE_CELL: u32 = 1 << 12;
pub const OT_MD_INL_FLAG_MULTILINE_SOFT_JOINED: u32 = 1 << 13;
pub const OT_MD_INL_FLAG_HTML_BLOCK_FALLBACK: u32 = 1 << 14;

pub const OT_MD_WS_SOFT_LINE_BREAK: u32 = 1;
pub const OT_MD_WS_JOINED_CONTINUATION_EDGE: u32 = 2;
pub const OT_MD_WS_INACTIVE_COLLAPSE: u32 = 3;
pub const OT_MD_WS_HARD_LINE_BREAK: u32 = 4;
pub const OT_MD_WS_FLAG_HTML_BLOCK_FALLBACK: u32 = 1 << 0;

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTUtf16Range {
    pub loc: u32,
    pub len: u32,
}

impl OTUtf16Range {
    pub const NONE: Self = Self {
        loc: OT_UTF16_LOC_NONE,
        len: 0,
    };

    #[must_use]
    pub const fn from_u16(range: Utf16Range) -> Self {
        Self {
            loc: range.loc,
            len: range.len,
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct OTStringSlice {
    pub offset: u32,
    pub len: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownLineRecord {
    pub line_number: u32,
    pub flags: u32,
    pub indent_cols: u32,
    pub line_range: OTUtf16Range,
    pub content_range: OTUtf16Range,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownCheckpoint {
    pub line_number: u32,
    pub line_range: OTUtf16Range,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownParagraphSpan {
    pub start_line: u32,
    pub end_line: u32,
    pub start_utf8_col: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownBlockRecord {
    pub kind: u32,
    pub flags: u32,
    pub start_line: u32,
    pub end_line: u32,
    pub prefix_max_end_line: u32,
    pub level: u16,
    pub aux_u16: u16,
    pub full_range: OTUtf16Range,
    pub content_range: OTUtf16Range,
    pub range_a: OTUtf16Range,
    pub range_b: OTUtf16Range,
    pub range_c: OTUtf16Range,
    pub range_d: OTUtf16Range,
    pub range_e: OTUtf16Range,
    pub body_range: OTUtf16Range,
    pub child_first: u32,
    pub child_count: u32,
    pub primary_text: OTStringSlice,
    pub secondary_text: OTStringSlice,
}

impl OTMarkdownBlockRecord {
    fn blank(kind: u32, start_line: u32, end_line: u32) -> Self {
        Self {
            kind,
            flags: 0,
            start_line,
            end_line,
            prefix_max_end_line: 0,
            level: 0,
            aux_u16: 0,
            full_range: OTUtf16Range::NONE,
            content_range: OTUtf16Range::NONE,
            range_a: OTUtf16Range::NONE,
            range_b: OTUtf16Range::NONE,
            range_c: OTUtf16Range::NONE,
            range_d: OTUtf16Range::NONE,
            range_e: OTUtf16Range::NONE,
            body_range: OTUtf16Range::NONE,
            child_first: 0,
            child_count: 0,
            primary_text: OTStringSlice::default(),
            secondary_text: OTStringSlice::default(),
        }
    }
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownSubLine {
    pub line_number: u32,
    pub role: u16,
    pub aux_u16: u16,
    pub line_range: OTUtf16Range,
    pub content_range: OTUtf16Range,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownTableRow {
    pub line_number: u32,
    pub flags: u32,
    pub body_row_index: u32,
    pub line_range: OTUtf16Range,
    pub content_range: OTUtf16Range,
    pub closing_pipe_range: OTUtf16Range,
    pub cell_first: u32,
    pub cell_count: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownTableCell {
    pub leading_delimiter_range: OTUtf16Range,
    pub content_range: OTUtf16Range,
    pub trailing_spaces_range: OTUtf16Range,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct OTMarkdownInlineRecord {
    pub kind: u32,
    pub flags: u32,
    pub start_line: u32,
    pub end_line: u32,
    pub prefix_max_end_line: u32,
    pub full_range: OTUtf16Range,
    pub open_range: OTUtf16Range,
    pub inner_range: OTUtf16Range,
    pub close_range: OTUtf16Range,
    pub primary_str: OTStringSlice,
    pub secondary_str: OTStringSlice,
    pub explicit_width: f32,
    pub explicit_height: f32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownWhitespaceSpan {
    pub kind: u32,
    pub flags: u32,
    pub line_number: u32,
    pub range: OTUtf16Range,
}

#[repr(C)]
#[derive(Debug)]
pub struct OTMarkdownSyntaxResult {
    pub lines: *mut OTMarkdownLineRecord,
    pub line_count: usize,
    pub checkpoints: *mut OTMarkdownCheckpoint,
    pub checkpoint_count: usize,
    pub paragraphs: *mut OTMarkdownParagraphSpan,
    pub paragraph_count: usize,
    pub blocks: *mut OTMarkdownBlockRecord,
    pub block_count: usize,
    pub sub_lines: *mut OTMarkdownSubLine,
    pub sub_line_count: usize,
    pub table_rows: *mut OTMarkdownTableRow,
    pub table_row_count: usize,
    pub table_cells: *mut OTMarkdownTableCell,
    pub table_cell_count: usize,
    pub inlines: *mut OTMarkdownInlineRecord,
    pub inline_count: usize,
    pub whitespace: *mut OTMarkdownWhitespaceSpan,
    pub whitespace_count: usize,
    pub string_arena: *mut c_char,
    pub string_arena_len: usize,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OTMarkdownLineRegion {
    pub old_start_line: u32,
    pub old_end_line: u32,
    pub new_start_line: u32,
    pub new_end_line: u32,
}

#[derive(Default)]
struct ArenaBuilder {
    bytes: Vec<u8>,
}

impl ArenaBuilder {
    fn push(&mut self, s: &str) -> OTStringSlice {
        if s.is_empty() {
            return OTStringSlice::default();
        }
        let offset = self.bytes.len() as u32;
        let len = s.len() as u32;
        self.bytes.extend_from_slice(s.as_bytes());
        OTStringSlice { offset, len }
    }
}

struct FlatBuffers {
    blocks: Vec<OTMarkdownBlockRecord>,
    sub_lines: Vec<OTMarkdownSubLine>,
    table_rows: Vec<OTMarkdownTableRow>,
    table_cells: Vec<OTMarkdownTableCell>,
    arena: ArenaBuilder,
}

/// Parses Markdown into Folio's zero-rescan flat UTF-16 `OTMarkdownSyntaxResult` POD buffers.
///
/// # Safety
/// `markdown_utf8` must be null or a valid null-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn ot_engine_parse_markdown_syntax(
    markdown_utf8: *const c_char,
    source_code_mode: bool,
    max_styled_line_utf16_len: u32,
) -> *mut OTMarkdownSyntaxResult {
    ffi_catch_unwind(ptr::null_mut(), || {
        let markdown = if markdown_utf8.is_null() {
            ""
        } else {
            CStr::from_ptr(markdown_utf8).to_str().unwrap_or("")
        };
        let doc = parse_markdown_syntax(markdown, source_code_mode, max_styled_line_utf16_len);
        Box::into_raw(Box::new(pack_syntax_result(markdown, &doc)))
    })
}

/// Frees an `OTMarkdownSyntaxResult` allocated by `ot_engine_parse_markdown_syntax`.
///
/// # Safety
/// `result` must be null or a pointer returned by `ot_engine_parse_markdown_syntax`.
#[no_mangle]
pub unsafe extern "C" fn ot_engine_free_markdown_syntax(result: *mut OTMarkdownSyntaxResult) {
    ffi_catch_unwind((), || {
        if result.is_null() {
            return;
        }
        let res = Box::from_raw(result);
        free_pod_slice(res.lines, res.line_count);
        free_pod_slice(res.checkpoints, res.checkpoint_count);
        free_pod_slice(res.paragraphs, res.paragraph_count);
        free_pod_slice(res.blocks, res.block_count);
        free_pod_slice(res.sub_lines, res.sub_line_count);
        free_pod_slice(res.table_rows, res.table_row_count);
        free_pod_slice(res.table_cells, res.table_cell_count);
        free_pod_slice(res.inlines, res.inline_count);
        free_pod_slice(res.whitespace, res.whitespace_count);
        free_pod_slice(res.string_arena as *mut u8, res.string_arena_len);
    });
}

/// Checks whether a UTF-8 slice contains Markdown block-context syntax whose effect can reach
/// past a blank line (`<svg`, `</svg`, line-leading fence/math/HTML, GFM separator row, or
/// line-1 `---` front matter).
///
/// # Safety
/// `slice_utf8` must be null or a valid null-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn ot_engine_has_markdown_block_context_syntax(
    slice_utf8: *const c_char,
    starts_document: bool,
) -> bool {
    ffi_catch_unwind(false, || {
        if slice_utf8.is_null() {
            return false;
        }
        let slice = CStr::from_ptr(slice_utf8).to_str().unwrap_or("");
        has_markdown_block_context_syntax(slice, starts_document)
    })
}

fn vec_into_raw_parts<T>(vec: Vec<T>) -> (*mut T, usize) {
    if vec.is_empty() {
        return (ptr::null_mut(), 0);
    }
    let mut boxed = vec.into_boxed_slice();
    let len = boxed.len();
    let ptr = boxed.as_mut_ptr();
    std::mem::forget(boxed);
    (ptr, len)
}

unsafe fn free_pod_slice<T>(ptr: *mut T, len: usize) {
    if !ptr.is_null() && len > 0 {
        let _ = Box::from_raw(ptr::slice_from_raw_parts_mut(ptr, len));
    }
}

fn pack_line_records(markdown: &str, doc: &MarkdownSyntaxDocument) -> Vec<OTMarkdownLineRecord> {
    let idx = &doc.line_index;
    let mut indented_mask = vec![false; idx.line_count() + 2];
    for blk in &doc.blocks {
        if matches!(blk.kind, SyntaxBlockKind::IndentedCode { .. }) {
            for ln in blk.start_line..=blk.end_line {
                if let Some(slot) = indented_mask.get_mut(ln as usize) {
                    *slot = true;
                }
            }
        }
    }

    idx.lines()
        .iter()
        .map(|info| {
            let mut flags = 0u32;
            if info.is_blank {
                flags |= OT_MD_LINE_FLAG_IS_BLANK;
            }
            if info.over_max_len {
                flags |= OT_MD_LINE_FLAG_OVER_MAX_LEN;
            }
            if indented_mask
                .get(info.line_number as usize)
                .copied()
                .unwrap_or(false)
            {
                flags |= OT_MD_LINE_FLAG_IN_INDENTED_CODE;
            }
            let raw_l = &markdown[info.content_byte_range.clone()];
            if raw_l.starts_with("    ") || raw_l.starts_with('\t') {
                flags |= OT_MD_LINE_FLAG_HAS_CODE_INDENT;
            }
            OTMarkdownLineRecord {
                line_number: info.line_number,
                flags,
                indent_cols: info.indent_cols,
                line_range: OTUtf16Range::from_u16(info.utf16_range),
                content_range: OTUtf16Range::from_u16(info.content_utf16_range),
            }
        })
        .collect()
}

fn pack_whitespace_spans(doc: &MarkdownSyntaxDocument) -> Vec<OTMarkdownWhitespaceSpan> {
    let idx = &doc.line_index;
    doc.whitespace_spans
        .iter()
        .map(|ws| OTMarkdownWhitespaceSpan {
            kind: match ws.kind {
                SyntaxWhitespaceKind::SoftLineBreak => OT_MD_WS_SOFT_LINE_BREAK,
                SyntaxWhitespaceKind::JoinedContinuationEdge => OT_MD_WS_JOINED_CONTINUATION_EDGE,
                SyntaxWhitespaceKind::InactiveProseCollapse => OT_MD_WS_INACTIVE_COLLAPSE,
                SyntaxWhitespaceKind::HardLineBreak => OT_MD_WS_HARD_LINE_BREAK,
            },
            flags: if ws.in_webview_html_block {
                OT_MD_WS_FLAG_HTML_BLOCK_FALLBACK
            } else {
                0
            },
            line_number: ws.line_number,
            range: to_u16(idx, ws.byte_range.clone()),
        })
        .collect()
}

fn pack_syntax_result(markdown: &str, doc: &MarkdownSyntaxDocument) -> OTMarkdownSyntaxResult {
    let idx = &doc.line_index;
    let lines = pack_line_records(markdown, doc);
    let checkpoints: Vec<OTMarkdownCheckpoint> = doc
        .checkpoints
        .iter()
        .filter_map(|cp| {
            let info = idx.line(cp.line_number)?;
            Some(OTMarkdownCheckpoint {
                line_number: cp.line_number,
                line_range: OTUtf16Range::from_u16(info.utf16_range),
            })
        })
        .collect();
    let paragraphs: Vec<OTMarkdownParagraphSpan> = doc
        .paragraphs
        .iter()
        .map(|p| OTMarkdownParagraphSpan {
            start_line: p.start_line,
            end_line: p.end_line,
            start_utf8_col: p.start_utf8_col,
        })
        .collect();

    let mut bufs = FlatBuffers {
        blocks: Vec::with_capacity(doc.blocks.len()),
        sub_lines: Vec::new(),
        table_rows: Vec::new(),
        table_cells: Vec::new(),
        arena: ArenaBuilder::default(),
    };
    for blk in &doc.blocks {
        pack_block(markdown, idx, blk, &mut bufs);
    }
    sort_and_index_flat_blocks(&mut bufs.blocks);

    let mut inlines: Vec<OTMarkdownInlineRecord> = doc
        .inlines
        .iter()
        .map(|inl| pack_inline(idx, inl, &mut bufs.arena))
        .collect();
    let mut max_inl_end = 0u32;
    for rec in &mut inlines {
        max_inl_end = max_inl_end.max(rec.end_line);
        rec.prefix_max_end_line = max_inl_end;
    }
    let whitespace = pack_whitespace_spans(doc);

    let (lines_ptr, line_count) = vec_into_raw_parts(lines);
    let (cp_ptr, checkpoint_count) = vec_into_raw_parts(checkpoints);
    let (para_ptr, paragraph_count) = vec_into_raw_parts(paragraphs);
    let (blk_ptr, block_count) = vec_into_raw_parts(bufs.blocks);
    let (sub_ptr, sub_line_count) = vec_into_raw_parts(bufs.sub_lines);
    let (tr_ptr, table_row_count) = vec_into_raw_parts(bufs.table_rows);
    let (tc_ptr, table_cell_count) = vec_into_raw_parts(bufs.table_cells);
    let (inl_ptr, inline_count) = vec_into_raw_parts(inlines);
    let (ws_ptr, whitespace_count) = vec_into_raw_parts(whitespace);
    let (arena_u8, string_arena_len) = vec_into_raw_parts(bufs.arena.bytes);

    OTMarkdownSyntaxResult {
        lines: lines_ptr,
        line_count,
        checkpoints: cp_ptr,
        checkpoint_count,
        paragraphs: para_ptr,
        paragraph_count,
        blocks: blk_ptr,
        block_count,
        sub_lines: sub_ptr,
        sub_line_count,
        table_rows: tr_ptr,
        table_row_count,
        table_cells: tc_ptr,
        table_cell_count,
        inlines: inl_ptr,
        inline_count,
        whitespace: ws_ptr,
        whitespace_count,
        string_arena: arena_u8 as *mut c_char,
        string_arena_len,
    }
}

fn sort_and_index_flat_blocks(blocks: &mut [OTMarkdownBlockRecord]) {
    blocks.sort_by(|a, b| {
        a.start_line
            .cmp(&b.start_line)
            .then_with(|| a.full_range.loc.cmp(&b.full_range.loc))
            .then_with(|| flat_block_rank(a).cmp(&flat_block_rank(b)))
    });
    let mut max_end = 0u32;
    for blk in blocks {
        max_end = max_end.max(blk.end_line);
        blk.prefix_max_end_line = max_end;
    }
}

const fn flat_block_rank(rec: &OTMarkdownBlockRecord) -> u8 {
    if (rec.flags & OT_MD_BLOCK_FLAG_HTML_BLOCK_FALLBACK) != 0 {
        3
    } else if rec.kind == OT_MD_SYNTAX_BLOCKQUOTE_LINE {
        0
    } else if rec.kind == OT_MD_SYNTAX_LIST_ITEM_LINE {
        1
    } else {
        2
    }
}

fn to_u16(idx: &LineIndex, range: Range<usize>) -> OTUtf16Range {
    OTUtf16Range::from_u16(idx.byte_range_to_utf16(range))
}

fn to_opt_u16(idx: &LineIndex, range: Option<&Range<usize>>) -> OTUtf16Range {
    range.map_or(OTUtf16Range::NONE, |r| to_u16(idx, r.clone()))
}

const fn base_block_flags(blk: &SyntaxBlock) -> u32 {
    let mut f = 0u32;
    if blk.in_blockquote {
        f |= OT_MD_BLOCK_FLAG_IN_BLOCKQUOTE;
    }
    if blk.in_webview_html_block {
        f |= OT_MD_BLOCK_FLAG_HTML_BLOCK_FALLBACK;
    }
    f
}

fn apply_list_container_flags(spec: Option<ListIndentSpec>, rec: &mut OTMarkdownBlockRecord) {
    if let Some(s) = spec {
        rec.flags |= OT_MD_BLOCK_FLAG_HAS_LIST_CONTAINER;
        if s.is_ordered {
            rec.flags |= OT_MD_BLOCK_FLAG_IS_ORDERED;
        }
        if s.is_task {
            rec.flags |= OT_MD_BLOCK_FLAG_IS_TASK;
        }
        rec.level = u16::from(s.nest_level);
    }
}

fn pack_heading_block(idx: &LineIndex, blk: &SyntaxBlock, bufs: &mut FlatBuffers) {
    match &blk.kind {
        SyntaxBlockKind::AtxHeading {
            level,
            prefix_bytes,
            title_bytes,
            closing_bytes,
            title,
        } => {
            let mut rec = OTMarkdownBlockRecord::blank(
                OT_MD_SYNTAX_ATX_HEADING,
                blk.start_line,
                blk.end_line,
            );
            rec.flags = base_block_flags(blk);
            rec.level = u16::from(*level);
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            rec.range_a = to_u16(idx, prefix_bytes.clone());
            rec.range_b = to_u16(idx, title_bytes.clone());
            rec.range_c = to_opt_u16(idx, closing_bytes.as_ref());
            rec.primary_text = bufs.arena.push(title);
            bufs.blocks.push(rec);
        }
        SyntaxBlockKind::SetextHeading {
            level,
            title_lines,
            underline_line,
            underline_bytes,
            title,
        } => {
            let mut rec = OTMarkdownBlockRecord::blank(
                OT_MD_SYNTAX_SETEXT_HEADING,
                blk.start_line,
                blk.end_line,
            );
            rec.flags = base_block_flags(blk);
            rec.level = u16::from(*level);
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            rec.range_a = idx.line(*underline_line).map_or(OTUtf16Range::NONE, |i| {
                OTUtf16Range::from_u16(i.utf16_range)
            });
            rec.range_b = to_u16(idx, underline_bytes.clone());
            rec.child_first = bufs.sub_lines.len() as u32;
            for sub in title_lines {
                if let SyntaxSubLine::SetextTitleLine {
                    line_number,
                    content_bytes,
                } = sub
                {
                    if let Some(ti) = idx.line(*line_number) {
                        bufs.sub_lines.push(OTMarkdownSubLine {
                            line_number: *line_number,
                            role: OT_MD_SUBLINE_SETEXT_TITLE,
                            aux_u16: 0,
                            line_range: OTUtf16Range::from_u16(ti.utf16_range),
                            content_range: to_u16(idx, content_bytes.clone()),
                        });
                    }
                }
            }
            rec.child_count = (bufs.sub_lines.len() as u32) - rec.child_first;
            rec.primary_text = bufs.arena.push(title);
            bufs.blocks.push(rec);
        }
        _ => {}
    }
}

fn pack_block(markdown: &str, idx: &LineIndex, blk: &SyntaxBlock, bufs: &mut FlatBuffers) {
    match &blk.kind {
        SyntaxBlockKind::AtxHeading { .. } | SyntaxBlockKind::SetextHeading { .. } => {
            pack_heading_block(idx, blk, bufs);
        }
        SyntaxBlockKind::FencedCode { .. } => pack_fenced_code_block(markdown, idx, blk, bufs),
        SyntaxBlockKind::IndentedCode { lines, .. } => {
            let mut rec = OTMarkdownBlockRecord::blank(
                OT_MD_SYNTAX_INDENTED_CODE,
                blk.start_line,
                blk.end_line,
            );
            rec.flags = base_block_flags(blk);
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            rec.child_first = bufs.sub_lines.len() as u32;
            for sub in lines {
                if let SyntaxSubLine::IndentedCodeLine { line_number, .. } = sub {
                    if let Some(li) = idx.line(*line_number) {
                        bufs.sub_lines.push(OTMarkdownSubLine {
                            line_number: *line_number,
                            role: OT_MD_SUBLINE_INDENTED_CODE,
                            aux_u16: 0,
                            line_range: OTUtf16Range::from_u16(li.utf16_range),
                            content_range: OTUtf16Range::from_u16(li.content_utf16_range),
                        });
                    }
                }
            }
            rec.child_count = (bufs.sub_lines.len() as u32) - rec.child_first;
            bufs.blocks.push(rec);
        }
        SyntaxBlockKind::DisplayMath { .. }
        | SyntaxBlockKind::RawSvgBlock { .. }
        | SyntaxBlockKind::HtmlBlock { .. }
        | SyntaxBlockKind::ThematicBreak => pack_rich_leaf_block(idx, blk, bufs),
        SyntaxBlockKind::Blockquote { lines, .. } => pack_blockquote_lines(idx, blk, lines, bufs),
        SyntaxBlockKind::ListItem { .. } => pack_list_item_line(markdown, idx, blk, bufs),
        SyntaxBlockKind::LinkRefDef {
            prefix_bytes,
            dest_bytes,
            title_bytes,
            url,
            title,
            ..
        } => {
            let mut rec = OTMarkdownBlockRecord::blank(
                OT_MD_SYNTAX_LINK_REF_DEF,
                blk.start_line,
                blk.end_line,
            );
            rec.flags = base_block_flags(blk);
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            rec.range_a = to_u16(idx, prefix_bytes.clone());
            rec.range_b = to_u16(idx, dest_bytes.clone());
            rec.range_c = to_opt_u16(idx, title_bytes.as_ref());
            rec.primary_text = bufs.arena.push(title.as_deref().unwrap_or(""));
            rec.secondary_text = bufs.arena.push(url);
            bufs.blocks.push(rec);
        }
        SyntaxBlockKind::Table {
            alignments, rows, ..
        } => pack_table_block(idx, blk, alignments, rows, bufs),
        SyntaxBlockKind::Paragraph { lines, .. } => pack_paragraph_lines(idx, blk, lines, bufs),
    }
}

fn pack_fenced_code_block(
    markdown: &str,
    idx: &LineIndex,
    blk: &SyntaxBlock,
    bufs: &mut FlatBuffers,
) {
    let SyntaxBlockKind::FencedCode {
        has_closing_fence,
        language,
        fence_offset,
        open_fence_bytes,
        close_fence_bytes,
        body_lines,
        enclosing_list,
        ..
    } = &blk.kind
    else {
        return;
    };
    let mut rec =
        OTMarkdownBlockRecord::blank(OT_MD_SYNTAX_FENCED_CODE, blk.start_line, blk.end_line);
    rec.flags = base_block_flags(blk);
    if *has_closing_fence {
        rec.flags |= OT_MD_BLOCK_FLAG_HAS_CLOSING_DELIM;
    }
    apply_list_container_flags(*enclosing_list, &mut rec);
    rec.aux_u16 = *fence_offset;
    rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
    rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
    rec.range_a = to_u16(idx, open_fence_bytes.clone());
    rec.range_b = to_opt_u16(idx, close_fence_bytes.as_ref());
    rec.child_first = bufs.sub_lines.len() as u32;

    if let Some(open_info) = idx.line(blk.start_line) {
        bufs.sub_lines.push(OTMarkdownSubLine {
            line_number: blk.start_line,
            role: OT_MD_SUBLINE_FENCE_OPEN,
            aux_u16: *fence_offset,
            line_range: OTUtf16Range::from_u16(open_info.utf16_range),
            content_range: OTUtf16Range::from_u16(open_info.content_utf16_range),
        });
    }
    let mut diagram_slices = Vec::new();
    let is_rich_body = *has_closing_fence
        && (language.eq_ignore_ascii_case("mermaid")
            || language.eq_ignore_ascii_case("svg")
            || language.eq_ignore_ascii_case("carousel"));
    for sub in body_lines {
        if let SyntaxSubLine::CodeLine {
            line_number,
            leading_spaces,
            ..
        } = sub
        {
            if let Some(li) = idx.line(*line_number) {
                if is_rich_body {
                    diagram_slices.push(&markdown[li.content_byte_range.clone()]);
                }
                bufs.sub_lines.push(OTMarkdownSubLine {
                    line_number: *line_number,
                    role: OT_MD_SUBLINE_FENCE_BODY,
                    aux_u16: *leading_spaces,
                    line_range: OTUtf16Range::from_u16(li.utf16_range),
                    content_range: OTUtf16Range::from_u16(li.content_utf16_range),
                });
            }
        }
    }
    if *has_closing_fence {
        if let Some(close_info) = idx.line(blk.end_line) {
            let close_sp = markdown.as_bytes()[close_info.content_byte_range.clone()]
                .iter()
                .take_while(|&&b| b == b' ')
                .count()
                .min(usize::from(u16::MAX)) as u16;
            bufs.sub_lines.push(OTMarkdownSubLine {
                line_number: blk.end_line,
                role: OT_MD_SUBLINE_FENCE_CLOSE,
                aux_u16: close_sp,
                line_range: OTUtf16Range::from_u16(close_info.utf16_range),
                content_range: OTUtf16Range::from_u16(close_info.content_utf16_range),
            });
        }
    }
    rec.child_count = (bufs.sub_lines.len() as u32) - rec.child_first;
    rec.primary_text = bufs.arena.push(language);
    if is_rich_body {
        let joined = diagram_slices.join("\n");
        rec.secondary_text = bufs.arena.push(joined.trim());
    }
    bufs.blocks.push(rec);
}

fn pack_display_math_block(idx: &LineIndex, blk: &SyntaxBlock, bufs: &mut FlatBuffers) {
    let SyntaxBlockKind::DisplayMath {
        has_closing_delimiter,
        is_single_line,
        open_delim_bytes,
        close_delim_bytes,
        multiline_latex,
        lines,
        ..
    } = &blk.kind
    else {
        return;
    };
    let mut rec =
        OTMarkdownBlockRecord::blank(OT_MD_SYNTAX_DISPLAY_MATH, blk.start_line, blk.end_line);
    rec.flags = base_block_flags(blk);
    if *has_closing_delimiter {
        rec.flags |= OT_MD_BLOCK_FLAG_HAS_CLOSING_DELIM;
    }
    if *is_single_line {
        rec.flags |= OT_MD_BLOCK_FLAG_IS_SINGLE_LINE;
    }
    rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
    rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
    rec.range_a = to_u16(idx, open_delim_bytes.clone());
    rec.range_b = to_opt_u16(idx, close_delim_bytes.as_ref());
    rec.child_first = bufs.sub_lines.len() as u32;
    for sub in lines {
        if let SyntaxSubLine::DisplayMathLine { line_number, role } = sub {
            if let Some(li) = idx.line(*line_number) {
                let r_code = match role {
                    DisplayMathLineRole::SingleLine => OT_MD_SUBLINE_MATH_SINGLE,
                    DisplayMathLineRole::OpenDelimiter => OT_MD_SUBLINE_MATH_OPEN,
                    DisplayMathLineRole::Body => OT_MD_SUBLINE_MATH_BODY,
                    DisplayMathLineRole::CloseDelimiter => OT_MD_SUBLINE_MATH_CLOSE,
                };
                bufs.sub_lines.push(OTMarkdownSubLine {
                    line_number: *line_number,
                    role: r_code,
                    aux_u16: 0,
                    line_range: OTUtf16Range::from_u16(li.utf16_range),
                    content_range: OTUtf16Range::from_u16(li.content_utf16_range),
                });
            }
        }
    }
    rec.child_count = (bufs.sub_lines.len() as u32) - rec.child_first;
    rec.primary_text = bufs.arena.push(multiline_latex);
    bufs.blocks.push(rec);
}

fn pack_rich_leaf_block(idx: &LineIndex, blk: &SyntaxBlock, bufs: &mut FlatBuffers) {
    match &blk.kind {
        SyntaxBlockKind::DisplayMath { .. } => pack_display_math_block(idx, blk, bufs),
        SyntaxBlockKind::RawSvgBlock {
            is_single_line,
            raw_svg_source,
            ..
        } => {
            let mut rec = OTMarkdownBlockRecord::blank(
                OT_MD_SYNTAX_RAW_SVG_BLOCK,
                blk.start_line,
                blk.end_line,
            );
            rec.flags = base_block_flags(blk);
            if *is_single_line {
                rec.flags |= OT_MD_BLOCK_FLAG_IS_SINGLE_LINE;
            }
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            push_line_span_sublines(
                idx,
                blk.start_line,
                blk.end_line,
                OT_MD_SUBLINE_SVG_LINE,
                &mut rec,
                &mut bufs.sub_lines,
            );
            rec.primary_text = bufs.arena.push(raw_svg_source);
            bufs.blocks.push(rec);
        }
        SyntaxBlockKind::HtmlBlock { renders_in_webview } => {
            let mut rec =
                OTMarkdownBlockRecord::blank(OT_MD_SYNTAX_HTML_BLOCK, blk.start_line, blk.end_line);
            rec.flags = base_block_flags(blk);
            if *renders_in_webview {
                rec.flags |= OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW;
            }
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            push_line_span_sublines(
                idx,
                blk.start_line,
                blk.end_line,
                OT_MD_SUBLINE_HTML_LINE,
                &mut rec,
                &mut bufs.sub_lines,
            );
            bufs.blocks.push(rec);
        }
        SyntaxBlockKind::ThematicBreak => {
            let mut rec = OTMarkdownBlockRecord::blank(
                OT_MD_SYNTAX_THEMATIC_BREAK,
                blk.start_line,
                blk.end_line,
            );
            rec.flags = base_block_flags(blk);
            rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
            rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
            bufs.blocks.push(rec);
        }
        _ => {}
    }
}

fn push_line_span_sublines(
    idx: &LineIndex,
    start_line: u32,
    end_line: u32,
    role: u16,
    rec: &mut OTMarkdownBlockRecord,
    sub_lines: &mut Vec<OTMarkdownSubLine>,
) {
    rec.child_first = sub_lines.len() as u32;
    for ln in start_line..=end_line {
        if let Some(li) = idx.line(ln) {
            sub_lines.push(OTMarkdownSubLine {
                line_number: ln,
                role,
                aux_u16: 0,
                line_range: OTUtf16Range::from_u16(li.utf16_range),
                content_range: OTUtf16Range::from_u16(li.content_utf16_range),
            });
        }
    }
    rec.child_count = (sub_lines.len() as u32) - rec.child_first;
}

fn pack_blockquote_lines(
    idx: &LineIndex,
    blk: &SyntaxBlock,
    lines: &[SyntaxSubLine],
    bufs: &mut FlatBuffers,
) {
    for sub in lines {
        let SyntaxSubLine::BlockquoteLine {
            line_number,
            nest_level,
            marker_bytes,
            body_bytes,
            inner_atx,
        } = sub
        else {
            continue;
        };
        let Some(li) = idx.line(*line_number) else {
            continue;
        };
        let mut rec =
            OTMarkdownBlockRecord::blank(OT_MD_SYNTAX_BLOCKQUOTE_LINE, *line_number, *line_number);
        rec.flags = base_block_flags(blk);
        rec.level = u16::from(*nest_level);
        rec.full_range = OTUtf16Range::from_u16(li.utf16_range);
        rec.content_range = OTUtf16Range::from_u16(li.content_utf16_range);
        rec.range_a = to_u16(idx, marker_bytes.clone());
        if let Some(atx) = inner_atx {
            rec.aux_u16 = u16::from(atx.level);
            rec.range_c = to_u16(idx, atx.prefix_bytes.clone());
            rec.range_d = to_opt_u16(idx, atx.closing_bytes.as_ref());
            rec.body_range = to_u16(idx, atx.title_bytes.clone());
            rec.primary_text = bufs.arena.push(&atx.title);
        } else {
            rec.body_range = to_u16(idx, body_bytes.clone());
        }
        bufs.blocks.push(rec);
    }
}

fn pack_list_item_line(markdown: &str, idx: &LineIndex, blk: &SyntaxBlock, bufs: &mut FlatBuffers) {
    let SyntaxBlockKind::ListItem {
        is_ordered,
        is_task,
        is_checked,
        nest_level,
        indent_cols,
        leading_ws_bytes,
        marker_symbol_bytes,
        post_marker_ws_bytes,
        box_bytes,
        space_after_box_bytes,
        body_bytes,
        ..
    } = &blk.kind
    else {
        return;
    };
    let Some(s_info) = idx.line(blk.start_line) else {
        return;
    };
    let mut rec =
        OTMarkdownBlockRecord::blank(OT_MD_SYNTAX_LIST_ITEM_LINE, blk.start_line, blk.start_line);
    rec.flags = base_block_flags(blk);
    if *is_ordered {
        rec.flags |= OT_MD_BLOCK_FLAG_IS_ORDERED;
    } else if markdown.as_bytes().get(marker_symbol_bytes.start) == Some(&b'*') {
        rec.flags |= OT_MD_BLOCK_FLAG_STAR_BULLET;
    }
    if *is_task {
        rec.flags |= OT_MD_BLOCK_FLAG_IS_TASK;
    }
    if *is_checked {
        rec.flags |= OT_MD_BLOCK_FLAG_IS_CHECKED;
    }
    rec.level = u16::from(*nest_level);
    rec.aux_u16 = (*indent_cols).min(u32::from(u16::MAX)) as u16;
    rec.full_range = OTUtf16Range::from_u16(s_info.utf16_range);
    rec.content_range = OTUtf16Range::from_u16(s_info.content_utf16_range);
    rec.range_a = to_u16(idx, leading_ws_bytes.clone());
    rec.range_b = to_u16(idx, marker_symbol_bytes.clone());
    rec.range_c = to_u16(idx, post_marker_ws_bytes.clone());
    rec.range_d = to_opt_u16(idx, box_bytes.as_ref());
    rec.range_e = to_opt_u16(idx, space_after_box_bytes.as_ref());
    rec.body_range = to_u16(idx, body_bytes.clone());
    bufs.blocks.push(rec);
}

fn pack_paragraph_lines(
    idx: &LineIndex,
    blk: &SyntaxBlock,
    lines: &[ParagraphLineRecord],
    bufs: &mut FlatBuffers,
) {
    for pl in lines {
        let Some(li) = idx.line(pl.line_number) else {
            continue;
        };
        let mut rec = OTMarkdownBlockRecord::blank(
            OT_MD_SYNTAX_PARAGRAPH_LINE,
            pl.line_number,
            pl.line_number,
        );
        rec.flags = base_block_flags(blk);
        apply_list_container_flags(pl.list_container, &mut rec);
        rec.aux_u16 = pl.leading_indent_cols;
        rec.full_range = OTUtf16Range::from_u16(li.utf16_range);
        rec.content_range = OTUtf16Range::from_u16(li.content_utf16_range);
        rec.range_a = to_u16(idx, pl.leading_ws_bytes.clone());
        rec.body_range = to_u16(idx, pl.body_bytes.clone());
        bufs.blocks.push(rec);
    }
}

fn pack_table_block(
    idx: &LineIndex,
    blk: &SyntaxBlock,
    alignments: &[crate::markdown::TableColumnAlignment],
    rows: &[SyntaxTableRow],
    bufs: &mut FlatBuffers,
) {
    let mut rec = OTMarkdownBlockRecord::blank(OT_MD_SYNTAX_TABLE, blk.start_line, blk.end_line);
    rec.flags = base_block_flags(blk);
    let max_cols = rows
        .iter()
        .map(|r| r.cells.len())
        .max()
        .unwrap_or(0)
        .max(alignments.len())
        .max(1);
    rec.level = max_cols.min(usize::from(u16::MAX)) as u16;
    rec.full_range = OTUtf16Range::from_u16(blk.utf16_range(idx));
    rec.content_range = OTUtf16Range::from_u16(blk.content_utf16_range(idx));
    rec.child_first = bufs.table_rows.len() as u32;

    for row in rows {
        let cell_first = bufs.table_cells.len() as u32;
        for cell in &row.cells {
            bufs.table_cells.push(OTMarkdownTableCell {
                leading_delimiter_range: to_u16(idx, cell.leading_delimiter_bytes.clone()),
                content_range: to_u16(idx, cell.content_bytes.clone()),
                trailing_spaces_range: to_u16(idx, cell.trailing_spaces_bytes.clone()),
            });
        }
        let cell_count = (bufs.table_cells.len() as u32) - cell_first;
        let mut r_flags = 0u32;
        if row.is_header {
            r_flags |= OT_MD_TABLE_ROW_FLAG_HEADER;
        }
        if row.is_separator {
            r_flags |= OT_MD_TABLE_ROW_FLAG_SEPARATOR;
        }
        bufs.table_rows.push(OTMarkdownTableRow {
            line_number: row.line_number,
            flags: r_flags,
            body_row_index: row.body_row_index,
            line_range: to_u16(idx, row.line_bytes.clone()),
            content_range: to_u16(idx, row.content_bytes.clone()),
            closing_pipe_range: to_opt_u16(idx, row.closing_pipe_bytes.as_ref()),
            cell_first,
            cell_count,
        });
    }
    rec.child_count = (bufs.table_rows.len() as u32) - rec.child_first;
    let align_str: String = (0..max_cols)
        .map(|i| alignments.get(i).map_or('n', |a| a.as_char()))
        .collect();
    rec.primary_text = bufs.arena.push(&align_str);
    bufs.blocks.push(rec);
}

fn pack_inline(
    idx: &LineIndex,
    inl: &SyntaxInline,
    arena: &mut ArenaBuilder,
) -> OTMarkdownInlineRecord {
    let mut flags = 0u32;
    if inl.in_table_cell {
        flags |= OT_MD_INL_FLAG_IN_TABLE_CELL;
    }
    if inl.is_multiline_soft_joined {
        flags |= OT_MD_INL_FLAG_MULTILINE_SOFT_JOINED;
    }
    if inl.in_webview_html_block {
        flags |= OT_MD_INL_FLAG_HTML_BLOCK_FALLBACK;
    }
    let mut rec = OTMarkdownInlineRecord {
        kind: 0,
        flags,
        start_line: inl.start_line,
        end_line: inl.end_line,
        prefix_max_end_line: 0,
        full_range: OTUtf16Range::from_u16(inl.full_utf16(idx)),
        open_range: OTUtf16Range::from_u16(inl.open_utf16(idx)),
        inner_range: OTUtf16Range::from_u16(inl.inner_utf16(idx)),
        close_range: OTUtf16Range::from_u16(inl.close_utf16(idx)),
        primary_str: OTStringSlice::default(),
        secondary_str: OTStringSlice::default(),
        explicit_width: 0.0,
        explicit_height: 0.0,
    };
    if let Some(html_kind) = fill_html_inline(&inl.kind, arena, &mut rec) {
        rec.kind = html_kind;
        return rec;
    }
    rec.kind = fill_markdown_inline(&inl.kind, arena, &mut rec);
    rec
}

fn fill_markdown_inline(
    kind: &SyntaxInlineKind,
    arena: &mut ArenaBuilder,
    rec: &mut OTMarkdownInlineRecord,
) -> u32 {
    match kind {
        SyntaxInlineKind::Code {
            literal,
            space_stripped,
            ..
        } => {
            if *space_stripped {
                rec.flags |= OT_MD_INL_FLAG_SPACE_STRIPPED;
            }
            rec.primary_str = arena.push(literal);
            OT_MD_INL_CODE
        }
        SyntaxInlineKind::Math { latex } => {
            rec.primary_str = arena.push(latex);
            OT_MD_INL_MATH
        }
        SyntaxInlineKind::Escape { .. } => {
            rec.close_range = OTUtf16Range::NONE;
            OT_MD_INL_ESCAPE
        }
        SyntaxInlineKind::Link {
            url,
            title,
            is_reference,
        } => {
            if *is_reference {
                rec.flags |= OT_MD_INL_FLAG_IS_REFERENCE;
            }
            rec.primary_str = arena.push(url);
            rec.secondary_str = arena.push(title.as_deref().unwrap_or(""));
            OT_MD_INL_LINK
        }
        SyntaxInlineKind::Image {
            alt,
            url,
            is_reference,
            ..
        } => {
            if *is_reference {
                rec.flags |= OT_MD_INL_FLAG_IS_REFERENCE;
            }
            rec.primary_str = arena.push(url);
            rec.secondary_str = arena.push(alt);
            OT_MD_INL_IMAGE
        }
        SyntaxInlineKind::AnchorImage { alt, image_url, .. } => {
            rec.flags |= OT_MD_INL_FLAG_IS_ANCHOR_IMAGE;
            rec.primary_str = arena.push(image_url);
            rec.secondary_str = arena.push(alt);
            OT_MD_INL_IMAGE
        }
        SyntaxInlineKind::AngleAutolink { url } => {
            rec.primary_str = arena.push(url);
            OT_MD_INL_ANGLE_AUTOLINK
        }
        SyntaxInlineKind::BareAutolink { url } => {
            rec.open_range = OTUtf16Range::NONE;
            rec.close_range = OTUtf16Range::NONE;
            rec.primary_str = arena.push(url);
            OT_MD_INL_BARE_AUTOLINK
        }
        SyntaxInlineKind::Emphasis => OT_MD_INL_EMPH,
        SyntaxInlineKind::Strong => OT_MD_INL_STRONG,
        SyntaxInlineKind::StrongEmphasis => OT_MD_INL_STRONG_EMPH,
        SyntaxInlineKind::Strikethrough => OT_MD_INL_STRIKETHROUGH,
        _ => OT_MD_INL_HIGHLIGHT,
    }
}

fn fill_html_inline(
    kind: &SyntaxInlineKind,
    arena: &mut ArenaBuilder,
    rec: &mut OTMarkdownInlineRecord,
) -> Option<u32> {
    match kind {
        SyntaxInlineKind::HtmlBr => {
            rec.inner_range = OTUtf16Range::NONE;
            rec.close_range = OTUtf16Range::NONE;
            Some(OT_MD_INL_HTML_BR)
        }
        SyntaxInlineKind::HtmlMedia {
            is_video,
            src,
            alt,
            explicit_width,
            explicit_height,
            ..
        } => {
            if *is_video {
                rec.flags |= OT_MD_INL_FLAG_IS_VIDEO;
            }
            rec.inner_range = OTUtf16Range::NONE;
            rec.close_range = OTUtf16Range::NONE;
            rec.primary_str = arena.push(src);
            rec.secondary_str = arena.push(alt);
            rec.explicit_width = explicit_width.unwrap_or(0.0);
            rec.explicit_height = explicit_height.unwrap_or(0.0);
            Some(OT_MD_INL_HTML_MEDIA)
        }
        SyntaxInlineKind::HtmlPaired { tag } => {
            rec.flags |= html_tag_subtype(*tag);
            Some(OT_MD_INL_HTML_PAIRED)
        }
        SyntaxInlineKind::HtmlStandaloneFold { tag } => {
            rec.flags |= html_tag_subtype(*tag);
            rec.inner_range = OTUtf16Range::NONE;
            rec.close_range = OTUtf16Range::NONE;
            Some(OT_MD_INL_HTML_DETAILS)
        }
        SyntaxInlineKind::HtmlSvg {
            normalized_svg,
            width,
            height,
        } => {
            rec.inner_range = OTUtf16Range::NONE;
            rec.close_range = OTUtf16Range::NONE;
            rec.primary_str = arena.push(normalized_svg);
            rec.explicit_width = *width;
            rec.explicit_height = *height;
            Some(OT_MD_INL_HTML_SVG)
        }
        _ => None,
    }
}

const fn html_tag_subtype(tag: HtmlInlineTagKind) -> u32 {
    match tag {
        HtmlInlineTagKind::Kbd => OT_MD_HTML_TAG_KBD,
        HtmlInlineTagKind::Underline => OT_MD_HTML_TAG_UNDERLINE,
        HtmlInlineTagKind::Strikethrough => OT_MD_HTML_TAG_STRIKETHROUGH,
        HtmlInlineTagKind::Mark => OT_MD_HTML_TAG_MARK,
        HtmlInlineTagKind::Superscript => OT_MD_HTML_TAG_SUPERSCRIPT,
        HtmlInlineTagKind::Subscript => OT_MD_HTML_TAG_SUBSCRIPT,
        HtmlInlineTagKind::Bold => OT_MD_HTML_TAG_BOLD,
        HtmlInlineTagKind::Italic => OT_MD_HTML_TAG_ITALIC,
        HtmlInlineTagKind::Code => OT_MD_HTML_TAG_CODE,
        HtmlInlineTagKind::Details => OT_MD_HTML_TAG_DETAILS,
        HtmlInlineTagKind::Summary => OT_MD_HTML_TAG_SUMMARY,
        HtmlInlineTagKind::Span => OT_MD_HTML_TAG_SPAN,
        HtmlInlineTagKind::LineBreak => OT_MD_HTML_TAG_NONE,
    }
}

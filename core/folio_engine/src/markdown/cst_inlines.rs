use std::ffi::CStr;
use std::ops::Range;
use std::os::raw::c_char;

use super::cmark_sys::{
    cmark_node_first_child, cmark_node_get_end_column, cmark_node_get_end_line,
    cmark_node_get_literal, cmark_node_get_start_column, cmark_node_get_start_line,
    cmark_node_get_title, cmark_node_get_type, cmark_node_get_type_string, cmark_node_get_url,
    cmark_node_last_child, cmark_node_next, CmarkNode, CMARK_NODE_CODE, CMARK_NODE_EMPH,
    CMARK_NODE_HTML_INLINE, CMARK_NODE_IMAGE, CMARK_NODE_LINK, CMARK_NODE_STRONG, CMARK_NODE_TEXT,
};
use super::line_index::{strip_line_containers, LineIndex};
use super::syntax::{SyntaxInline, SyntaxInlineKind};
use super::types::HtmlInlineTagKind;
use super::xml_attr::extract_xml_attr;

#[derive(Debug, Clone)]
pub(crate) struct BlockLineMapEntry {
    pub line_number: u32,
    pub content_start_byte: usize,
    pub content_end_byte: usize,
    pub partial_tab_spaces: usize,
}

#[derive(Debug, Clone)]
pub(crate) struct BlockTextMapper<'a> {
    pub markdown: &'a str,
    pub line1_block_offset: usize,
    pub line_shift: u32,
    pub lines: Vec<BlockLineMapEntry>,
    pub cell_escaped_pipes: Vec<usize>,
    pub search_cursor_byte: usize,
    pub block_end_byte: usize,
}

impl<'a> BlockTextMapper<'a> {
    pub fn for_block(
        markdown: &'a str,
        line_index: &LineIndex,
        start_line: u32,
        end_line: u32,
        line1_content_start_byte: usize,
        bq_depth: u32,
        list_indents: &[u32],
    ) -> Self {
        let mut lines = Vec::with_capacity((end_line.saturating_sub(start_line) + 1) as usize);
        let mut line1_block_offset = 0usize;
        let mut block_end_byte = 0usize;

        for ln in start_line..=end_line {
            let Some(info) = line_index.line(ln) else {
                continue;
            };
            block_end_byte = info.content_byte_range.end;
            if ln == start_line {
                let start_b = line1_content_start_byte
                    .clamp(info.content_byte_range.start, info.content_byte_range.end);
                line1_block_offset = start_b - info.content_byte_range.start;
                lines.push(BlockLineMapEntry {
                    line_number: ln,
                    content_start_byte: start_b,
                    content_end_byte: info.content_byte_range.end,
                    partial_tab_spaces: 0,
                });
            } else {
                let raw_line = &markdown.as_bytes()[info.content_byte_range.clone()];
                let stripped = strip_line_containers(raw_line, bq_depth, list_indents);
                let (rel_start, tab_spaces) = if stripped.all_containers_matched {
                    (stripped.first_nonspace_byte, 0)
                } else {
                    (stripped.content_start_byte, stripped.partial_tab_spaces)
                };
                lines.push(BlockLineMapEntry {
                    line_number: ln,
                    content_start_byte: info.content_byte_range.start + rel_start,
                    content_end_byte: info.content_byte_range.end,
                    partial_tab_spaces: tab_spaces,
                });
            }
        }

        let search_cursor_byte = lines.first().map_or(0, |e| e.content_start_byte);
        Self {
            markdown,
            line1_block_offset,
            line_shift: 0,
            lines,
            cell_escaped_pipes: Vec::new(),
            search_cursor_byte,
            block_end_byte,
        }
    }

    pub fn for_table_cell(
        markdown: &'a str,
        line_number: u32,
        cell_content_bytes: Range<usize>,
        table_start_col_1based: u32,
        row_first_nonspace_byte: usize,
    ) -> Self {
        let line1_block_offset = (table_start_col_1based.saturating_sub(1) as usize)
            + cell_content_bytes
                .start
                .saturating_sub(row_first_nonspace_byte);
        let cell_bytes = &markdown.as_bytes()[cell_content_bytes.clone()];
        let mut cell_escaped_pipes = Vec::new();
        let mut r = 0usize;
        let mut w = 0usize;
        while r < cell_bytes.len() {
            if cell_bytes[r] == b'\\' && cell_bytes.get(r + 1) == Some(&b'|') {
                cell_escaped_pipes.push(w);
                r += 1;
            }
            r += 1;
            w += 1;
        }
        Self {
            markdown,
            line1_block_offset,
            line_shift: 0,
            lines: vec![BlockLineMapEntry {
                line_number,
                content_start_byte: cell_content_bytes.start,
                content_end_byte: cell_content_bytes.end,
                partial_tab_spaces: 0,
            }],
            cell_escaped_pipes,
            search_cursor_byte: cell_content_bytes.start,
            block_end_byte: cell_content_bytes.end,
        }
    }

    fn entry_for_line(&self, line: u32) -> Option<&BlockLineMapEntry> {
        let adjusted = line.saturating_add(self.line_shift);
        let first = self.lines.first()?.line_number;
        let idx = usize::try_from(adjusted.checked_sub(first)?).ok()?;
        self.lines.get(idx)
    }

    fn unescaped_to_raw_rel(&self, rel: usize, is_end: bool) -> usize {
        if self.cell_escaped_pipes.is_empty() {
            return rel;
        }
        let shifts = if is_end {
            self.cell_escaped_pipes.partition_point(|&w| w < rel)
        } else {
            self.cell_escaped_pipes.partition_point(|&w| w <= rel)
        };
        rel + shifts
    }

    pub fn col_to_start_byte(&self, line: u32, col_1based: u32) -> Option<usize> {
        let entry = self.entry_for_line(line)?;
        let col0 = (col_1based as usize).saturating_sub(1);
        let rel = col0.saturating_sub(self.line1_block_offset);
        let raw_rel = self.unescaped_to_raw_rel(rel, false);
        let byte = if raw_rel < entry.partial_tab_spaces {
            entry.content_start_byte.saturating_sub(1)
        } else {
            entry.content_start_byte + (raw_rel - entry.partial_tab_spaces)
        };
        Some(snap_utf8_left(
            self.markdown,
            byte.min(entry.content_end_byte),
        ))
    }

    pub fn col_to_end_byte(&self, line: u32, col_1based: u32) -> Option<usize> {
        let entry = self.entry_for_line(line)?;
        let col_end = col_1based as usize;
        let rel = col_end.saturating_sub(self.line1_block_offset);
        let raw_rel = self.unescaped_to_raw_rel(rel, true);
        let byte = if raw_rel <= entry.partial_tab_spaces {
            entry.content_start_byte
        } else {
            entry.content_start_byte + (raw_rel - entry.partial_tab_spaces)
        };
        Some(snap_utf8_right(
            self.markdown,
            byte.min(entry.content_end_byte),
        ))
    }

    /// `adjust_subj_node_newlines` in `cmark-gfm` (`inlines.c:302`) sets `node->end_column = since_newline`
    /// WITHOUT adding `subj->block_offset` when `CODE` or `HTML_INLINE` crosses a newline!
    pub fn multiline_leaf_end_byte(&self, line: u32, col_since_nl: u32) -> Option<usize> {
        let entry = self.entry_for_line(line)?;
        let raw_rel = col_since_nl as usize;
        let byte = if raw_rel <= entry.partial_tab_spaces {
            entry.content_start_byte
        } else {
            entry.content_start_byte + (raw_rel - entry.partial_tab_spaces)
        };
        Some(snap_utf8_right(
            self.markdown,
            byte.min(entry.content_end_byte),
        ))
    }
}

fn snap_utf8_left(text: &str, mut idx: usize) -> usize {
    idx = idx.min(text.len());
    while idx > 0 && !text.is_char_boundary(idx) {
        idx -= 1;
    }
    idx
}

fn snap_utf8_right(text: &str, mut idx: usize) -> usize {
    idx = idx.min(text.len());
    while idx < text.len() && !text.is_char_boundary(idx) {
        idx += 1;
    }
    idx
}

pub(crate) unsafe fn cstr_string(ptr: *const c_char) -> String {
    if ptr.is_null() {
        String::new()
    } else {
        CStr::from_ptr(ptr).to_string_lossy().into_owned()
    }
}

pub(crate) unsafe fn cstr_opt_nonempty(ptr: *const c_char) -> Option<String> {
    let s = cstr_string(ptr);
    (!s.is_empty()).then_some(s)
}

pub(crate) unsafe fn collect_plain_text(node: *mut CmarkNode, out: &mut String) {
    if node.is_null() {
        return;
    }
    let lit = cmark_node_get_literal(node);
    if !lit.is_null() {
        out.push_str(&CStr::from_ptr(lit).to_string_lossy());
    }
    let mut child = cmark_node_first_child(node);
    while !child.is_null() {
        collect_plain_text(child, out);
        child = cmark_node_next(child);
    }
}

unsafe fn max_descendant_end_line(node: *mut CmarkNode) -> u32 {
    let mut best = cmark_node_get_end_line(node).max(0) as u32;
    let mut child = cmark_node_first_child(node);
    while !child.is_null() {
        best = best.max(max_descendant_end_line(child));
        child = cmark_node_next(child);
    }
    best
}

pub(crate) unsafe fn collect_children_inlines(
    parent: *mut CmarkNode,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    clamp_bounds: Option<(usize, usize)>,
    out: &mut Vec<SyntaxInline>,
) {
    let mut child = cmark_node_first_child(parent);
    while !child.is_null() {
        if cmark_node_get_type(child) == CMARK_NODE_HTML_INLINE {
            if let Some(next_after_html) = try_consume_html_inline(child, mapper, line_index, out) {
                child = next_after_html;
                continue;
            }
        }
        visit_single_inline(child, mapper, line_index, clamp_bounds, out);
        child = cmark_node_next(child);
    }
}

unsafe fn visit_single_inline(
    node: *mut CmarkNode,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    clamp_bounds: Option<(usize, usize)>,
    out: &mut Vec<SyntaxInline>,
) {
    let ntype = cmark_node_get_type(node);
    match ntype {
        CMARK_NODE_TEXT => {
            let sl = cmark_node_get_start_line(node).max(0) as u32;
            let sc = cmark_node_get_start_column(node).max(0) as u32;
            if let Some(sb) = mapper.col_to_start_byte(sl, sc) {
                mapper.search_cursor_byte = mapper.search_cursor_byte.max(sb);
            }
        }
        CMARK_NODE_CODE => emit_code_inline(node, mapper, line_index, out),
        CMARK_NODE_EMPH | CMARK_NODE_STRONG => {
            emit_emph_or_strong(node, ntype, mapper, line_index, clamp_bounds, out);
        }
        CMARK_NODE_LINK | CMARK_NODE_IMAGE => {
            emit_link_or_image(node, ntype == CMARK_NODE_IMAGE, mapper, line_index, out);
        }
        _ => {
            let type_ptr = cmark_node_get_type_string(node);
            if !type_ptr.is_null() && CStr::from_ptr(type_ptr).to_bytes() == b"strikethrough" {
                emit_strikethrough(node, mapper, line_index, clamp_bounds, out);
            } else {
                collect_children_inlines(node, mapper, line_index, clamp_bounds, out);
            }
        }
    }
}

unsafe fn emit_code_inline(
    node: *mut CmarkNode,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) {
    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let sc = cmark_node_get_start_column(node).max(0) as u32;
    let el = cmark_node_get_end_line(node).max(0) as u32;
    let ec = cmark_node_get_end_column(node).max(0) as u32;
    let Some(raw_inner_start) = mapper.col_to_start_byte(sl, sc) else {
        return;
    };
    let Some(raw_inner_end) = (if el > sl {
        mapper.multiline_leaf_end_byte(el, ec)
    } else {
        mapper.col_to_end_byte(el, ec)
    }) else {
        return;
    };
    let bytes = mapper.markdown.as_bytes();
    let mut tick_open = raw_inner_start;
    while tick_open > 0 && bytes[tick_open - 1] == b'`' {
        tick_open -= 1;
    }
    let tick_count = raw_inner_start - tick_open;
    let mut tick_close = raw_inner_end;
    while tick_close < bytes.len()
        && bytes[tick_close] == b'`'
        && (tick_close - raw_inner_end) < tick_count
    {
        tick_close += 1;
    }
    if tick_count == 0
        || tick_close - raw_inner_end != tick_count
        || raw_inner_end < raw_inner_start
    {
        return;
    }

    let raw_slice = &bytes[raw_inner_start..raw_inner_end];
    let space_stripped = raw_slice.len() >= 2
        && matches!(raw_slice.first(), Some(b' ' | b'\n' | b'\r'))
        && matches!(raw_slice.last(), Some(b' ' | b'\n' | b'\r'))
        && raw_slice
            .iter()
            .any(|&b| !matches!(b, b' ' | b'\n' | b'\r'));
    let (open_bytes, inner_bytes, close_bytes) =
        if space_stripped && raw_slice.first() == Some(&b' ') && raw_slice.last() == Some(&b' ') {
            (
                tick_open..(raw_inner_start + 1),
                (raw_inner_start + 1)..(raw_inner_end - 1),
                (raw_inner_end - 1)..tick_close,
            )
        } else {
            (
                tick_open..raw_inner_start,
                raw_inner_start..raw_inner_end,
                raw_inner_end..tick_close,
            )
        };
    mapper.search_cursor_byte = mapper.search_cursor_byte.max(tick_close);
    out.push(SyntaxInline {
        start_line: line_index.line_for_byte(tick_open),
        end_line: line_index.line_for_byte(tick_close.saturating_sub(1)),
        prefix_max_end_line: 0,
        full_bytes: tick_open..tick_close,
        open_bytes,
        inner_bytes,
        close_bytes,
        kind: SyntaxInlineKind::Code {
            literal: cstr_string(cmark_node_get_literal(node)),
            raw_backtick_open_bytes: tick_open..raw_inner_start,
            raw_backtick_close_bytes: raw_inner_end..tick_close,
            space_stripped,
        },
    });
}

unsafe fn emit_emph_or_strong(
    node: *mut CmarkNode,
    ntype: i32,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    clamp_bounds: Option<(usize, usize)>,
    out: &mut Vec<SyntaxInline>,
) {
    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let sc = cmark_node_get_start_column(node).max(0) as u32;
    let el = max_descendant_end_line(node);
    let ec = cmark_node_get_end_column(node).max(0) as u32;
    let (Some(mut s), Some(mut e)) = (
        mapper.col_to_start_byte(sl, sc),
        mapper.col_to_end_byte(el, ec),
    ) else {
        return;
    };
    if let Some((min_s, max_e)) = clamp_bounds {
        s = s.max(min_s);
        e = e.min(max_e);
    }
    let bytes = mapper.markdown.as_bytes();
    let first = cmark_node_first_child(node);
    let last = cmark_node_last_child(node);
    let opposite = if ntype == CMARK_NODE_EMPH {
        CMARK_NODE_STRONG
    } else {
        CMARK_NODE_EMPH
    };
    if !first.is_null()
        && first == last
        && cmark_node_get_type(first) == opposite
        && e >= s + 6
        && matches!(bytes.get(s..s + 3), Some(b"***" | b"___"))
        && bytes.get(e - 3..e) == bytes.get(s..s + 3)
    {
        out.push(SyntaxInline {
            start_line: line_index.line_for_byte(s),
            end_line: line_index.line_for_byte(e.saturating_sub(1)),
            prefix_max_end_line: 0,
            full_bytes: s..e,
            open_bytes: s..(s + 3),
            inner_bytes: (s + 3)..(e - 3),
            close_bytes: (e - 3)..e,
            kind: SyntaxInlineKind::StrongEmphasis,
        });
        collect_children_inlines(first, mapper, line_index, Some((s + 3, e - 3)), out);
        mapper.search_cursor_byte = mapper.search_cursor_byte.max(e);
        return;
    }

    let dlen = if ntype == CMARK_NODE_STRONG { 2 } else { 1 };
    if e < s + dlen * 2 {
        return;
    }
    let kind = if ntype == CMARK_NODE_STRONG {
        SyntaxInlineKind::Strong
    } else {
        SyntaxInlineKind::Emphasis
    };
    out.push(SyntaxInline {
        start_line: line_index.line_for_byte(s),
        end_line: line_index.line_for_byte(e.saturating_sub(1)),
        prefix_max_end_line: 0,
        full_bytes: s..e,
        open_bytes: s..(s + dlen),
        inner_bytes: (s + dlen)..(e - dlen),
        close_bytes: (e - dlen)..e,
        kind,
    });
    collect_children_inlines(node, mapper, line_index, Some((s + dlen, e - dlen)), out);
    mapper.search_cursor_byte = mapper.search_cursor_byte.max(e);
}

unsafe fn emit_strikethrough(
    node: *mut CmarkNode,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    clamp_bounds: Option<(usize, usize)>,
    out: &mut Vec<SyntaxInline>,
) {
    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let sc = cmark_node_get_start_column(node).max(0) as u32;
    let el = max_descendant_end_line(node);
    let ec = cmark_node_get_end_column(node).max(0) as u32;
    let Some(mut s) = mapper.col_to_start_byte(sl, sc) else {
        return;
    };
    let mut e = mapper.col_to_end_byte(el, ec).unwrap_or(s);
    if let Some((min_s, max_e)) = clamp_bounds {
        s = s.max(min_s);
        e = e.min(max_e);
    }
    let bytes = mapper.markdown.as_bytes();
    if e < s + 4 || bytes.get(e - 2..e) != Some(b"~~") {
        if let Some(rel) = mapper
            .markdown
            .get(s + 2..mapper.block_end_byte)
            .and_then(|rest| rest.find("~~"))
        {
            e = s + 2 + rel + 2;
        }
    }
    if e < s + 4 {
        return;
    }
    out.push(SyntaxInline {
        start_line: line_index.line_for_byte(s),
        end_line: line_index.line_for_byte(e.saturating_sub(1)),
        prefix_max_end_line: 0,
        full_bytes: s..e,
        open_bytes: s..(s + 2),
        inner_bytes: (s + 2)..(e - 2),
        close_bytes: (e - 2)..e,
        kind: SyntaxInlineKind::Strikethrough,
    });
    collect_children_inlines(node, mapper, line_index, Some((s + 2, e - 2)), out);
    mapper.search_cursor_byte = mapper.search_cursor_byte.max(e);
}

unsafe fn emit_link_or_image(
    node: *mut CmarkNode,
    is_image: bool,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) {
    let url = cstr_string(cmark_node_get_url(node));
    let title = cstr_opt_nonempty(cmark_node_get_title(node));
    let mut plain_text = String::new();
    collect_plain_text(node, &mut plain_text);

    if !is_image {
        if let Some(autolink) = try_resolve_autolink(node, &url, &plain_text, mapper, line_index) {
            mapper.search_cursor_byte = mapper.search_cursor_byte.max(autolink.full_bytes.end);
            out.push(autolink);
            return;
        }
    }

    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let sc = cmark_node_get_start_column(node).max(0) as u32;
    let el = max_descendant_end_line(node);
    let ec = cmark_node_get_end_column(node).max(0) as u32;
    let (Some(s), Some(e)) = (
        mapper.col_to_start_byte(sl, sc),
        mapper.col_to_end_byte(el, ec),
    ) else {
        return;
    };
    if e <= s {
        return;
    }

    if !is_image && try_emit_anchor_image(node, s..e, &url, mapper, line_index, out) {
        mapper.search_cursor_byte = mapper.search_cursor_byte.max(e);
        return;
    }

    let open_len = if is_image { 2 } else { 1 };
    if e < s + open_len + 1 {
        return;
    }
    let inner_start = s + open_len;
    let child_start_idx = out.len();
    if !is_image {
        collect_children_inlines(node, mapper, line_index, Some((inner_start, e - 1)), out);
    }
    let min_close = out[child_start_idx..]
        .iter()
        .map(|inl| inl.full_bytes.end)
        .max()
        .unwrap_or(inner_start);
    let bracket_close = find_label_close_bracket(
        &mapper.markdown.as_bytes()[inner_start..e],
        min_close.saturating_sub(inner_start),
    )
    .map_or(e - 1, |rel| inner_start + rel);
    let is_reference = mapper
        .markdown
        .as_bytes()
        .get(bracket_close..bracket_close + 2)
        != Some(b"](");

    let kind = if is_image {
        SyntaxInlineKind::Image {
            alt: plain_text,
            url,
            title,
            is_reference,
        }
    } else {
        SyntaxInlineKind::Link {
            url,
            title,
            is_reference,
        }
    };
    out.insert(
        child_start_idx,
        SyntaxInline {
            start_line: line_index.line_for_byte(s),
            end_line: line_index.line_for_byte(e.saturating_sub(1)),
            prefix_max_end_line: 0,
            full_bytes: s..e,
            open_bytes: s..inner_start,
            inner_bytes: inner_start..bracket_close,
            close_bytes: bracket_close..e,
            kind,
        },
    );
    mapper.search_cursor_byte = mapper.search_cursor_byte.max(e);
}

unsafe fn try_emit_anchor_image(
    link_node: *mut CmarkNode,
    link_bytes: Range<usize>,
    link_url: &str,
    mapper: &BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) -> bool {
    let first = cmark_node_first_child(link_node);
    if first.is_null()
        || first != cmark_node_last_child(link_node)
        || cmark_node_get_type(first) != CMARK_NODE_IMAGE
    {
        return false;
    }
    let bytes = mapper.markdown.as_bytes();
    if bytes.get(link_bytes.start..link_bytes.start + 3) != Some(b"[![") {
        return false;
    }
    let img_el = max_descendant_end_line(first);
    let img_ec = cmark_node_get_end_column(first).max(0) as u32;
    let img_end = mapper
        .col_to_end_byte(img_el, img_ec)
        .unwrap_or(link_bytes.end.saturating_sub(1))
        .min(link_bytes.end);
    let alt_start = link_bytes.start + 3;
    if img_end <= alt_start {
        return false;
    }
    let Some(rel_close) = find_label_close_bracket(&bytes[alt_start..img_end], 0) else {
        return false;
    };
    let alt_end = alt_start + rel_close;
    let mut alt = String::new();
    collect_plain_text(first, &mut alt);
    out.push(SyntaxInline {
        start_line: line_index.line_for_byte(link_bytes.start),
        end_line: line_index.line_for_byte(link_bytes.end.saturating_sub(1)),
        prefix_max_end_line: 0,
        full_bytes: link_bytes.clone(),
        open_bytes: link_bytes.start..alt_start,
        inner_bytes: alt_start..alt_end,
        close_bytes: alt_end..link_bytes.end,
        kind: SyntaxInlineKind::AnchorImage {
            alt,
            image_url: cstr_string(cmark_node_get_url(first)),
            image_title: cstr_opt_nonempty(cmark_node_get_title(first)),
            link_url: link_url.to_string(),
        },
    });
    true
}

fn find_label_close_bracket(slice: &[u8], min_rel: usize) -> Option<usize> {
    let mut depth = 0usize;
    let mut i = 0usize;
    while i < slice.len() {
        match slice[i] {
            b'\\' => {
                i += 2;
                continue;
            }
            b'`' => {
                if let Some(end) = super::tables::skip_backtick_span(slice, i) {
                    i = end;
                    continue;
                }
            }
            b'[' => depth += 1,
            b']' => {
                if depth == 0 && i >= min_rel {
                    return Some(i);
                }
                depth = depth.saturating_sub(1);
            }
            _ => {}
        }
        i += 1;
    }
    None
}

unsafe fn try_resolve_autolink(
    node: *mut CmarkNode,
    url: &str,
    plain_text: &str,
    mapper: &BlockTextMapper<'_>,
    line_index: &LineIndex,
) -> Option<SyntaxInline> {
    let first = cmark_node_first_child(node);
    if first.is_null()
        || first != cmark_node_last_child(node)
        || cmark_node_get_type(first) != CMARK_NODE_TEXT
        || plain_text.is_empty()
    {
        return None;
    }
    let bytes = mapper.markdown.as_bytes();
    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let el = cmark_node_get_end_line(node).max(0) as u32;
    let ec = cmark_node_get_end_column(node).max(0) as u32;

    if sl == 0 {
        let search_from = mapper.search_cursor_byte.min(mapper.block_end_byte);
        let haystack = mapper.markdown.get(search_from..mapper.block_end_byte)?;
        let rel = haystack.find(plain_text)?;
        let s = search_from + rel;
        let e = s + plain_text.len();
        return Some(SyntaxInline {
            start_line: line_index.line_for_byte(s),
            end_line: line_index.line_for_byte(e.saturating_sub(1)),
            prefix_max_end_line: 0,
            full_bytes: s..e,
            open_bytes: s..s,
            inner_bytes: s..e,
            close_bytes: e..e,
            kind: SyntaxInlineKind::BareAutolink {
                url: url.to_string(),
            },
        });
    }

    let c_sl = cmark_node_get_start_line(first).max(0) as u32;
    let c_sc = cmark_node_get_start_column(first).max(0) as u32;
    let c_el = cmark_node_get_end_line(first).max(0) as u32;
    let c_ec = cmark_node_get_end_column(first).max(0) as u32;
    if let (Some(cs), Some(ce)) = (
        mapper.col_to_start_byte(c_sl, c_sc),
        mapper.col_to_end_byte(c_el, c_ec),
    ) {
        if cs > 0 && bytes.get(cs - 1) == Some(&b'<') && bytes.get(ce) == Some(&b'>') {
            return Some(SyntaxInline {
                start_line: line_index.line_for_byte(cs - 1),
                end_line: line_index.line_for_byte(ce),
                prefix_max_end_line: 0,
                full_bytes: (cs - 1)..(ce + 1),
                open_bytes: (cs - 1)..cs,
                inner_bytes: cs..ce,
                close_bytes: ce..(ce + 1),
                kind: SyntaxInlineKind::AngleAutolink {
                    url: url.to_string(),
                },
            });
        }
    }

    if sl == el && (plain_text.contains("://") || plain_text.starts_with("www.")) {
        let e = mapper.col_to_end_byte(el, ec)?;
        let s = e.checked_sub(plain_text.len())?;
        if bytes.get(s..e) == Some(plain_text.as_bytes())
            && bytes.get(s.wrapping_sub(1)) != Some(&b'[')
            && bytes.get(s.wrapping_sub(1)) != Some(&b'<')
        {
            return Some(SyntaxInline {
                start_line: line_index.line_for_byte(s),
                end_line: line_index.line_for_byte(e.saturating_sub(1)),
                prefix_max_end_line: 0,
                full_bytes: s..e,
                open_bytes: s..s,
                inner_bytes: s..e,
                close_bytes: e..e,
                kind: SyntaxInlineKind::BareAutolink {
                    url: url.to_string(),
                },
            });
        }
    }
    None
}

unsafe fn html_node_byte_range(
    node: *mut CmarkNode,
    mapper: &BlockTextMapper<'_>,
) -> Option<Range<usize>> {
    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let sc = cmark_node_get_start_column(node).max(0) as u32;
    let el = cmark_node_get_end_line(node).max(0) as u32;
    let ec = cmark_node_get_end_column(node).max(0) as u32;
    let s = mapper.col_to_start_byte(sl, sc)?;
    let e = if el > sl {
        mapper.multiline_leaf_end_byte(el, ec)?
    } else {
        mapper.col_to_end_byte(el, ec)?
    };
    (e > s).then_some(s..e)
}

unsafe fn try_consume_html_inline(
    node: *mut CmarkNode,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) -> Option<*mut CmarkNode> {
    let open_range = html_node_byte_range(node, mapper)?;
    let raw_tag = mapper.markdown.get(open_range.clone())?;
    let inner = raw_tag.strip_prefix('<')?.strip_suffix('>')?.trim();
    if inner.is_empty() {
        return None;
    }

    if let Some(closing_name) = inner.strip_prefix('/') {
        let cname = closing_name.trim().to_ascii_lowercase();
        if matches!(cname.as_str(), "details" | "summary") {
            let tag = if cname == "details" {
                HtmlInlineTagKind::Details
            } else {
                HtmlInlineTagKind::Summary
            };
            out.push(SyntaxInline {
                start_line: line_index.line_for_byte(open_range.start),
                end_line: line_index.line_for_byte(open_range.end.saturating_sub(1)),
                prefix_max_end_line: 0,
                full_bytes: open_range.clone(),
                open_bytes: open_range.clone(),
                inner_bytes: open_range.end..open_range.end,
                close_bytes: open_range.end..open_range.end,
                kind: SyntaxInlineKind::HtmlStandaloneFold { tag },
            });
            mapper.search_cursor_byte = mapper.search_cursor_byte.max(open_range.end);
            return Some(cmark_node_next(node));
        }
        return None;
    }

    let without_slash = inner.trim_end_matches('/').trim();
    let name_end = without_slash
        .find(char::is_whitespace)
        .unwrap_or(without_slash.len());
    let tag_name = without_slash[..name_end].to_ascii_lowercase();
    let attrs = &without_slash[name_end..];

    match tag_name.as_str() {
        "br" => {
            out.push(SyntaxInline {
                start_line: line_index.line_for_byte(open_range.start),
                end_line: line_index.line_for_byte(open_range.end.saturating_sub(1)),
                prefix_max_end_line: 0,
                full_bytes: open_range.clone(),
                open_bytes: open_range.clone(),
                inner_bytes: open_range.clone(),
                close_bytes: open_range.end..open_range.end,
                kind: SyntaxInlineKind::HtmlBr,
            });
            mapper.search_cursor_byte = mapper.search_cursor_byte.max(open_range.end);
            Some(cmark_node_next(node))
        }
        "img" | "video" => {
            consume_html_media_inline(node, &tag_name, attrs, open_range, mapper, line_index, out)
        }
        "svg" => consume_html_svg_inline(node, open_range, mapper, line_index, out),
        _ => {
            let inline_kind = map_paired_html_tag(&tag_name)?;
            consume_paired_html_inline(
                node,
                &tag_name,
                inline_kind,
                open_range,
                mapper,
                line_index,
                out,
            )
        }
    }
}

unsafe fn find_matching_close_html_sibling(
    start_after: *mut CmarkNode,
    tag_name: &str,
    mapper: &BlockTextMapper<'_>,
) -> Option<(*mut CmarkNode, Range<usize>)> {
    let mut cur = start_after;
    let mut depth = 1usize;
    while !cur.is_null() {
        if cmark_node_get_type(cur) == CMARK_NODE_HTML_INLINE {
            if let Some(r) = html_node_byte_range(cur, mapper) {
                let raw = mapper.markdown.get(r.clone()).unwrap_or("");
                if let Some(inner) = raw.strip_prefix('<').and_then(|s| s.strip_suffix('>')) {
                    let t = inner.trim();
                    if let Some(cn) = t.strip_prefix('/') {
                        if cn.trim().eq_ignore_ascii_case(tag_name) {
                            depth -= 1;
                            if depth == 0 {
                                return Some((cur, r));
                            }
                        }
                    } else if !t.ends_with('/') {
                        let n_end = t.find(char::is_whitespace).unwrap_or(t.len());
                        if t[..n_end].eq_ignore_ascii_case(tag_name) {
                            depth += 1;
                        }
                    }
                }
            }
        }
        cur = cmark_node_next(cur);
    }
    None
}

unsafe fn consume_html_media_inline(
    node: *mut CmarkNode,
    tag_name: &str,
    attrs: &str,
    open_range: Range<usize>,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) -> Option<*mut CmarkNode> {
    let mut full_end = open_range.end;
    let mut inner_slice = "";
    let mut next_node = cmark_node_next(node);
    if tag_name == "video" {
        if let Some((close_node, close_range)) =
            find_matching_close_html_sibling(next_node, "video", mapper)
        {
            inner_slice = mapper
                .markdown
                .get(open_range.end..close_range.start)
                .unwrap_or("");
            full_end = close_range.end;
            next_node = cmark_node_next(close_node);
        }
    }
    let raw_src =
        extract_xml_attr(attrs, "src").or_else(|| extract_xml_attr(inner_slice, "src"))?;
    let src = raw_src.replace("&amp;", "&");
    let alt = extract_xml_attr(attrs, "alt")
        .map(str::to_string)
        .unwrap_or_default();
    let title = extract_xml_attr(attrs, "title").map(str::to_string);
    let width =
        extract_xml_attr(attrs, "width").and_then(|w| w.trim_end_matches("px").parse::<u32>().ok());
    let height = extract_xml_attr(attrs, "height")
        .and_then(|h| h.trim_end_matches("px").parse::<u32>().ok());
    let full = open_range.start..full_end;
    out.push(SyntaxInline {
        start_line: line_index.line_for_byte(full.start),
        end_line: line_index.line_for_byte(full.end.saturating_sub(1)),
        prefix_max_end_line: 0,
        full_bytes: full.clone(),
        open_bytes: full.clone(),
        inner_bytes: full.end..full.end,
        close_bytes: full.end..full.end,
        kind: SyntaxInlineKind::HtmlMedia {
            is_video: tag_name == "video",
            src,
            alt,
            title,
            width,
            height,
        },
    });
    mapper.search_cursor_byte = mapper.search_cursor_byte.max(full_end);
    Some(next_node)
}

unsafe fn consume_html_svg_inline(
    node: *mut CmarkNode,
    open_range: Range<usize>,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) -> Option<*mut CmarkNode> {
    let (close_node, close_range) =
        find_matching_close_html_sibling(cmark_node_next(node), "svg", mapper)?;
    let full = open_range.start..close_range.end;
    let raw_svg = mapper.markdown.get(full.clone())?;
    let (normalized_svg, width, height) = crate::mermaid::normalize_svg_markup(raw_svg)?;
    out.push(SyntaxInline {
        start_line: line_index.line_for_byte(full.start),
        end_line: line_index.line_for_byte(full.end.saturating_sub(1)),
        prefix_max_end_line: 0,
        full_bytes: full.clone(),
        open_bytes: full.clone(),
        inner_bytes: full.end..full.end,
        close_bytes: full.end..full.end,
        kind: SyntaxInlineKind::HtmlSvg {
            normalized_svg,
            width,
            height,
        },
    });
    mapper.search_cursor_byte = mapper.search_cursor_byte.max(full.end);
    Some(cmark_node_next(close_node))
}

unsafe fn consume_paired_html_inline(
    node: *mut CmarkNode,
    tag_name: &str,
    inline_kind: HtmlInlineTagKind,
    open_range: Range<usize>,
    mapper: &mut BlockTextMapper<'_>,
    line_index: &LineIndex,
    out: &mut Vec<SyntaxInline>,
) -> Option<*mut CmarkNode> {
    if let Some((close_node, close_range)) =
        find_matching_close_html_sibling(cmark_node_next(node), tag_name, mapper)
    {
        let full = open_range.start..close_range.end;
        let inner = open_range.end..close_range.start;
        out.push(SyntaxInline {
            start_line: line_index.line_for_byte(full.start),
            end_line: line_index.line_for_byte(full.end.saturating_sub(1)),
            prefix_max_end_line: 0,
            full_bytes: full,
            open_bytes: open_range,
            inner_bytes: inner,
            close_bytes: close_range.clone(),
            kind: SyntaxInlineKind::HtmlPaired { tag: inline_kind },
        });
        if inline_kind != HtmlInlineTagKind::Code {
            let mut sub = cmark_node_next(node);
            while !sub.is_null() && sub != close_node {
                if cmark_node_get_type(sub) == CMARK_NODE_HTML_INLINE {
                    if let Some(after) = try_consume_html_inline(sub, mapper, line_index, out) {
                        sub = after;
                        continue;
                    }
                }
                visit_single_inline(sub, mapper, line_index, None, out);
                sub = cmark_node_next(sub);
            }
        }
        mapper.search_cursor_byte = mapper.search_cursor_byte.max(close_range.end);
        return Some(cmark_node_next(close_node));
    }

    matches!(
        inline_kind,
        HtmlInlineTagKind::Details | HtmlInlineTagKind::Summary
    )
    .then(|| {
        out.push(SyntaxInline {
            start_line: line_index.line_for_byte(open_range.start),
            end_line: line_index.line_for_byte(open_range.end.saturating_sub(1)),
            prefix_max_end_line: 0,
            full_bytes: open_range.clone(),
            open_bytes: open_range.clone(),
            inner_bytes: open_range.end..open_range.end,
            close_bytes: open_range.end..open_range.end,
            kind: SyntaxInlineKind::HtmlStandaloneFold { tag: inline_kind },
        });
        mapper.search_cursor_byte = mapper.search_cursor_byte.max(open_range.end);
        cmark_node_next(node)
    })
}

fn map_paired_html_tag(tag_name: &str) -> Option<HtmlInlineTagKind> {
    use HtmlInlineTagKind::{
        Bold, Code, Details, Italic, Kbd, Mark, Span, Strikethrough, Subscript, Summary,
        Superscript, Underline,
    };
    match tag_name {
        "kbd" => Some(Kbd),
        "u" | "ins" => Some(Underline),
        "s" | "del" | "strike" => Some(Strikethrough),
        "mark" => Some(Mark),
        "sup" => Some(Superscript),
        "sub" => Some(Subscript),
        "b" | "strong" => Some(Bold),
        "i" | "em" => Some(Italic),
        "code" => Some(Code),
        "details" => Some(Details),
        "summary" => Some(Summary),
        "span" => Some(Span),
        _ => None,
    }
}

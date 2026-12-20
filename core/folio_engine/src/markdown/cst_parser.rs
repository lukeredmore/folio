use std::cmp::Reverse;
use std::ffi::CStr;
use std::ops::Range;
use std::os::raw::{c_char, c_int};

use super::cmark_sys::{
    attach_extensions, cmark_gfm_extensions_get_table_alignments,
    cmark_gfm_extensions_get_table_columns, cmark_gfm_extensions_get_table_row_is_header,
    cmark_gfm_extensions_get_tasklist_item_checked, cmark_iter_free, cmark_iter_get_node,
    cmark_iter_new, cmark_iter_next, cmark_node_first_child, cmark_node_free,
    cmark_node_get_end_line, cmark_node_get_fence_info, cmark_node_get_fenced,
    cmark_node_get_heading_level, cmark_node_get_list_delim, cmark_node_get_list_start,
    cmark_node_get_list_tight, cmark_node_get_list_type, cmark_node_get_start_column,
    cmark_node_get_start_line, cmark_node_get_type, cmark_node_get_type_string, cmark_node_next,
    cmark_parser_feed, cmark_parser_finish, cmark_parser_free, cmark_parser_new,
    ensure_cmark_gfm_initialized, CmarkNode, CMARK_EVENT_DONE, CMARK_EVENT_ENTER, CMARK_LOCK,
    CMARK_NODE_BLOCK_QUOTE, CMARK_NODE_CODE_BLOCK, CMARK_NODE_FOOTNOTE_DEFINITION,
    CMARK_NODE_HEADING, CMARK_NODE_HTML_BLOCK, CMARK_NODE_LIST, CMARK_NODE_PARAGRAPH,
    CMARK_NODE_THEMATIC_BREAK, CMARK_OPT_DEFAULT, CMARK_OPT_FOOTNOTES, CMARK_OPT_SOURCEPOS,
    CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE, CMARK_OPT_UNSAFE, CMARK_ORDERED_LIST, CMARK_PAREN_DELIM,
    CMARK_PERIOD_DELIM, DEFAULT_GFM_EXTENSIONS,
};
use super::cst_blocks::{
    build_blockquote_block, build_fenced_code_block, build_indented_code_block,
    build_list_item_block, parse_atx_slice, parse_blockquote_prefix,
    prescan_display_math_and_svg_blocks, try_parse_link_ref_def, ListItemConfig,
};
use super::cst_inlines::{
    collect_children_inlines, collect_plain_text, cstr_string, BlockLineMapEntry, BlockTextMapper,
};
use super::cst_postpass::{
    collect_paragraph_whitespace, collect_single_range_inactive_whitespace, run_inline_postpasses,
    ProseLineKind, ProseLineSlice,
};
use super::html_block_classify::html_block_renders_in_webview;
use super::line_index::{strip_line_containers, LineIndex};
use super::syntax::{
    compute_block_prefix_max, compute_inline_prefix_max, ListIndentSpec, MarkdownCheckpoint,
    MarkdownParagraphSpan, MarkdownSyntaxDocument, ParagraphLineRecord, SyntaxBlock,
    SyntaxBlockKind, SyntaxInline, SyntaxSubLine, SyntaxWhitespaceKind, SyntaxWhitespaceSpan,
    TableColumnAlignment,
};
use super::tables::{
    is_gfm_table_candidate_line, is_gfm_table_delimiter_row, mask_table_pipes_for_cmark,
    parse_delimiter_alignments, parse_table_row_spans, split_gfm_table_cells,
};
use super::wiki_blocks::scan_wiki_blocks;

#[derive(Clone, Default)]
struct ContainerCtx {
    bq_depth: u32,
    list_indents: Vec<u32>,
    inside_blockquote: bool,
}

struct CstBuildState<'a> {
    markdown: &'a str,
    line_index: &'a LineIndex,
    extension_leaf_mask: Vec<bool>,
    covered_lines: Vec<bool>,
    list_start_lines: Vec<Option<Range<usize>>>,
    blockquote_prose_lines: Vec<Option<(u8, Range<usize>, bool)>>,
    paragraphs: Vec<MarkdownParagraphSpan>,
    blocks: Vec<SyntaxBlock>,
    inlines: Vec<SyntaxInline>,
    whitespace_spans: Vec<SyntaxWhitespaceSpan>,
}

#[must_use]
pub fn parse_markdown_syntax_default(markdown: &str) -> MarkdownSyntaxDocument {
    parse_markdown_syntax(markdown, false, 0)
}

/// Parses `markdown` into Folio's single authoritative cursor-independent `MarkdownSyntaxDocument`
/// backed by `cmark-gfm` (`CMARK_OPT_SOURCEPOS | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE`).
#[must_use]
pub fn parse_markdown_syntax(
    markdown: &str,
    source_code_mode: bool,
    max_styled_line_utf16_len: u32,
) -> MarkdownSyntaxDocument {
    let line_index = LineIndex::new(markdown, max_styled_line_utf16_len);
    if markdown.is_empty() {
        return MarkdownSyntaxDocument {
            line_index,
            checkpoints: Vec::new(),
            paragraphs: Vec::new(),
            blocks: Vec::new(),
            inlines: Vec::new(),
            whitespace_spans: Vec::new(),
        };
    }
    if source_code_mode {
        return parse_source_code_mode(markdown, line_index);
    }

    ensure_cmark_gfm_initialized();
    let masked = mask_table_pipes_for_cmark(markdown, &line_index);
    let total_lines = line_index.line_count();
    let mut state = CstBuildState {
        markdown,
        line_index: &line_index,
        extension_leaf_mask: vec![false; total_lines + 2],
        covered_lines: vec![false; total_lines + 2],
        list_start_lines: vec![None; total_lines + 2],
        blockquote_prose_lines: vec![None; total_lines + 2],
        paragraphs: Vec::new(),
        blocks: Vec::new(),
        inlines: Vec::new(),
        whitespace_spans: Vec::new(),
    };

    {
        let _guard = CMARK_LOCK
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        unsafe {
            let options = cmark_syntax_options();
            let parser = cmark_parser_new(options);
            if !parser.is_null() {
                attach_extensions(parser, DEFAULT_GFM_EXTENSIONS);
                cmark_parser_feed(parser, masked.as_ptr() as *const c_char, masked.len());
                let doc = cmark_parser_finish(parser);
                let mut code_or_html_mask = collect_code_and_html_mask(doc, markdown, &line_index);
                for wiki in scan_wiki_blocks(markdown, &line_index, &code_or_html_mask) {
                    emit_webview_block(wiki.start_line, wiki.end_line, false, true, &mut state);
                    for ln in wiki.start_line..=wiki.end_line {
                        state.extension_leaf_mask[ln as usize] = true;
                        code_or_html_mask[ln as usize] = true;
                    }
                }
                prescan_display_math_and_svg_blocks(
                    markdown,
                    &line_index,
                    &code_or_html_mask,
                    &mut state.extension_leaf_mask,
                    &mut state.blocks,
                );
                walk_block_children(doc, &ContainerCtx::default(), &mut state);
                cmark_node_free(doc);
                cmark_parser_free(parser);
            }
        }
    }

    collect_standalone_link_ref_defs(&mut state);
    let parts = (
        state.paragraphs,
        state.blocks,
        state.inlines,
        state.whitespace_spans,
    );
    finalize_syntax_document(markdown, line_index, parts)
}

const fn cmark_syntax_options() -> c_int {
    CMARK_OPT_DEFAULT
        | CMARK_OPT_UNSAFE
        | CMARK_OPT_FOOTNOTES
        | CMARK_OPT_SOURCEPOS
        | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE
}

fn parse_source_code_mode(markdown: &str, line_index: LineIndex) -> MarkdownSyntaxDocument {
    let mut blocks = Vec::new();
    let mut active_fence: Option<(u32, u8, usize, usize)> = None;
    let mut prev_setext_title: Option<(u32, Range<usize>, Range<usize>, String)> = None;
    for info in line_index.lines() {
        if info.over_max_len {
            prev_setext_title = None;
            continue;
        }
        let line = &markdown[info.content_byte_range.clone()];
        if let Some((open_ln, f_ch, f_len, f_off)) = active_fence {
            prev_setext_title = None;
            if is_closing_fence_in_source_mode(line, f_ch, f_len, f_off) {
                if let Some(blk) = build_fenced_code_block(
                    markdown,
                    &line_index,
                    open_ln,
                    info.line_number,
                    (f_ch, f_len, f_off, String::new()),
                    0,
                    &[],
                ) {
                    blocks.push(blk);
                }
                active_fence = None;
            }
            continue;
        }
        if let Some((f_ch, f_len, f_off)) = detect_source_mode_fence(line) {
            prev_setext_title = None;
            active_fence = Some((info.line_number, f_ch, f_len, f_off));
            continue;
        }
        if let Some(parts) = parse_atx_slice(line, info.content_byte_range.start) {
            prev_setext_title = None;
            blocks.push(SyntaxBlock {
                start_line: info.line_number,
                end_line: info.line_number,
                prefix_max_end_line: info.line_number,
                in_blockquote: false,
                in_webview_html_block: false,
                byte_range: info.byte_range.clone(),
                content_byte_range: info.content_byte_range.clone(),
                kind: SyntaxBlockKind::AtxHeading {
                    level: parts.level,
                    prefix_bytes: parts.prefix_bytes,
                    title_bytes: parts.title_bytes,
                    closing_bytes: parts.closing_bytes,
                    title: parts.title,
                },
            });
            continue;
        }
        if let Some(prev) = prev_setext_title.take() {
            if let Some(blk) = build_source_mode_setext_heading(prev, info, line) {
                blocks.push(blk);
                continue;
            }
        }
        let trimmed = line.trim();
        if !info.is_blank
            && !trimmed.starts_with('>')
            && info.indent_cols <= 3
            && !is_thematic_break_slice(line)
        {
            prev_setext_title = Some((
                info.line_number,
                info.byte_range.clone(),
                info.content_byte_range.clone(),
                trimmed.to_string(),
            ));
        }
    }
    if let Some((open_ln, f_ch, f_len, f_off)) = active_fence {
        let last_ln = line_index.line_count() as u32;
        if let Some(blk) = build_fenced_code_block(
            markdown,
            &line_index,
            open_ln,
            last_ln,
            (f_ch, f_len, f_off, String::new()),
            0,
            &[],
        ) {
            blocks.push(blk);
        }
    }
    blocks.sort_by_key(|b| b.start_line);
    compute_block_prefix_max(&mut blocks);
    MarkdownSyntaxDocument {
        line_index,
        checkpoints: Vec::new(),
        paragraphs: Vec::new(),
        blocks,
        inlines: Vec::new(),
        whitespace_spans: Vec::new(),
    }
}

fn build_source_mode_setext_heading(
    prev: (u32, Range<usize>, Range<usize>, String),
    info: &super::line_index::LineInfo,
    line: &str,
) -> Option<SyntaxBlock> {
    let level = parse_source_mode_setext_underline(line)?;
    let (prev_ln, prev_byte_range, prev_content_range, prev_title) = prev;
    Some(SyntaxBlock {
        start_line: prev_ln,
        end_line: info.line_number,
        prefix_max_end_line: info.line_number,
        in_blockquote: false,
        in_webview_html_block: false,
        byte_range: prev_byte_range.start..info.byte_range.end,
        content_byte_range: prev_content_range.start..info.content_byte_range.end,
        kind: SyntaxBlockKind::SetextHeading {
            level,
            title_lines: Vec::new(),
            underline_line: info.line_number,
            underline_bytes: info.content_byte_range.clone(),
            title: prev_title,
        },
    })
}

fn parse_source_mode_setext_underline(line: &str) -> Option<u8> {
    let leading = line.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 {
        return None;
    }
    let rest = line[leading..].trim_end_matches([' ', '\t']);
    let &first = rest.as_bytes().first()?;
    if first != b'=' && first != b'-' {
        return None;
    }
    if rest.bytes().all(|b| b == first) {
        Some(if first == b'=' { 1 } else { 2 })
    } else {
        None
    }
}

fn detect_source_mode_fence(line: &str) -> Option<(u8, usize, usize)> {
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
    if len < 3 || (first == b'`' && rest[len..].trim().contains('`')) {
        return None;
    }
    Some((first, len, leading))
}

fn is_closing_fence_in_source_mode(line: &str, ch: u8, min_len: usize, stripped_sp: usize) -> bool {
    let leading = line.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 + stripped_sp {
        return false;
    }
    let rest = &line[leading..];
    let count = rest.bytes().take_while(|&b| b == ch).count();
    count >= min_len && rest[count..].trim().is_empty()
}

unsafe fn collect_code_and_html_mask(
    doc: *mut CmarkNode,
    markdown: &str,
    line_index: &LineIndex,
) -> Vec<bool> {
    let mut mask = vec![false; line_index.line_count() + 2];
    let iter = cmark_iter_new(doc);
    loop {
        let ev = cmark_iter_next(iter);
        if ev == CMARK_EVENT_DONE {
            break;
        }
        if ev != CMARK_EVENT_ENTER {
            continue;
        }
        let node = cmark_iter_get_node(iter);
        let ntype = cmark_node_get_type(node);
        let sl = cmark_node_get_start_line(node).max(0) as u32;
        let mut el = cmark_node_get_end_line(node).max(0) as u32;
        if sl == 0 || el < sl {
            continue;
        }
        if ntype == CMARK_NODE_CODE_BLOCK {
            let (mut fl, mut fo, mut fc): (c_int, c_int, c_char) = (0, 0, 0);
            let fenced = cmark_node_get_fenced(node, &mut fl, &mut fo, &mut fc) != 0;
            if !fenced {
                while el > sl && line_index.line(el).is_some_and(|i| i.is_blank) {
                    el -= 1;
                }
            }
            for ln in sl..=el {
                if let Some(slot) = mask.get_mut(ln as usize) {
                    *slot = true;
                }
            }
        } else if ntype == CMARK_NODE_HTML_BLOCK {
            let starts_svg = line_index.line(sl).is_some_and(|i| {
                markdown[i.content_byte_range.clone()]
                    .trim_start()
                    .as_bytes()
                    .get(..4)
                    .is_some_and(|p| p.eq_ignore_ascii_case(b"<svg"))
            });
            if !starts_svg {
                let resolved_el = resolve_html_block_end_line(markdown, line_index, sl, el);
                for ln in sl..=resolved_el {
                    if let Some(slot) = mask.get_mut(ln as usize) {
                        *slot = true;
                    }
                }
            }
        }
    }
    cmark_iter_free(iter);
    mask
}

unsafe fn walk_block_children(
    parent: *mut CmarkNode,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    let mut child = cmark_node_first_child(parent);
    while !child.is_null() {
        visit_block_node(child, ctx, state);
        child = cmark_node_next(child);
    }
}

unsafe fn visit_block_node(
    node: *mut CmarkNode,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    let ntype = cmark_node_get_type(node);
    let sl = cmark_node_get_start_line(node).max(0) as u32;
    let el = cmark_node_get_end_line(node).max(0) as u32;
    if sl == 0 || el < sl {
        return;
    }

    match ntype {
        CMARK_NODE_BLOCK_QUOTE => {
            if !ctx.inside_blockquote {
                if let Some(bq) = build_blockquote_block(
                    state.markdown,
                    state.line_index,
                    sl,
                    el,
                    &state.extension_leaf_mask,
                ) {
                    if let SyntaxBlockKind::Blockquote { lines, .. } = &bq.kind {
                        for sub in lines {
                            if let SyntaxSubLine::BlockquoteLine {
                                line_number,
                                nest_level,
                                body_bytes,
                                inner_atx,
                                ..
                            } = sub
                            {
                                state.blockquote_prose_lines[*line_number as usize] =
                                    Some((*nest_level, body_bytes.clone(), inner_atx.is_some()));
                            }
                        }
                    }
                    mark_covered(&mut state.covered_lines, bq.start_line, bq.end_line);
                    state.blocks.push(bq);
                }
            }
            let next_ctx = ContainerCtx {
                bq_depth: ctx.bq_depth + 1,
                list_indents: ctx.list_indents.clone(),
                inside_blockquote: true,
            };
            walk_block_children(node, &next_ctx, state);
        }
        CMARK_NODE_LIST => visit_list_node(node, ctx, state),
        CMARK_NODE_CODE_BLOCK => visit_code_block_node(node, sl, el, ctx, state),
        CMARK_NODE_HEADING => visit_heading_node(node, sl, el, ctx, state),
        CMARK_NODE_THEMATIC_BREAK => {
            if !state.extension_leaf_mask[sl as usize] {
                if let Some(info) = state.line_index.line(sl).filter(|i| !i.over_max_len) {
                    mark_covered(&mut state.covered_lines, sl, sl);
                    state.blocks.push(SyntaxBlock {
                        start_line: sl,
                        end_line: sl,
                        prefix_max_end_line: 0,
                        in_blockquote: ctx.bq_depth > 0,
                        in_webview_html_block: false,
                        byte_range: info.byte_range.clone(),
                        content_byte_range: info.content_byte_range.clone(),
                        kind: SyntaxBlockKind::ThematicBreak,
                    });
                }
            }
        }
        CMARK_NODE_HTML_BLOCK => visit_html_block_node(sl, el, ctx, state),
        CMARK_NODE_PARAGRAPH => visit_paragraph_node(node, sl, el, ctx, state),
        CMARK_NODE_FOOTNOTE_DEFINITION => walk_block_children(node, ctx, state),
        _ => {
            let t_ptr = cmark_node_get_type_string(node);
            if !t_ptr.is_null() && CStr::from_ptr(t_ptr).to_bytes() == b"table" {
                visit_table_node(node, sl, el, ctx, state);
            }
        }
    }
}

fn raw_text_html_closing_tag(first_line: &str) -> Option<&'static str> {
    let trimmed = first_line.trim_start();
    for (open, close) in [
        ("<pre", "</pre"),
        ("<script", "</script"),
        ("<style", "</style"),
        ("<textarea", "</textarea"),
    ] {
        if trimmed
            .as_bytes()
            .get(..open.len())
            .is_some_and(|p| p.eq_ignore_ascii_case(open.as_bytes()))
        {
            let next = trimmed.as_bytes().get(open.len()).copied();
            if next.is_none() || matches!(next, Some(b'>' | b' ' | b'\t')) {
                return Some(close);
            }
        }
    }
    None
}

fn resolve_html_block_end_line(
    markdown: &str,
    line_index: &LineIndex,
    sl: u32,
    mut el: u32,
) -> u32 {
    if let Some(s_info) = line_index.line(sl) {
        if let Some(close_tag) =
            raw_text_html_closing_tag(&markdown[s_info.content_byte_range.clone()])
        {
            let total = line_index.line_count() as u32;
            for ln in sl..=total {
                if let Some(info) = line_index.line(ln) {
                    if markdown[info.content_byte_range.clone()]
                        .to_ascii_lowercase()
                        .contains(close_tag)
                    {
                        return ln;
                    }
                }
            }
            return total;
        }
    }
    while el > sl && line_index.line(el).is_some_and(|i| i.is_blank) {
        el -= 1;
    }
    el
}

unsafe fn visit_html_block_node(
    sl: u32,
    reported_el: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    if state.extension_leaf_mask[sl as usize] {
        return;
    }
    let el = resolve_html_block_end_line(state.markdown, state.line_index, sl, reported_el);
    emit_webview_block(sl, el, ctx.bq_depth > 0, false, state);
}

/// Pushes an HTML block for lines `sl..=el`, and the per-line fallback blocks that style its
/// source while the caret is in it. `always_webview` blocks (front matter and XWiki macro
/// groups) render in the web view; others render there when the classifier accepts them.
unsafe fn emit_webview_block(
    sl: u32,
    el: u32,
    in_blockquote: bool,
    always_webview: bool,
    state: &mut CstBuildState<'_>,
) {
    let (Some(s_info), Some(e_info)) = (state.line_index.line(sl), state.line_index.line(el))
    else {
        return;
    };
    mark_covered(&mut state.covered_lines, sl, el);
    let byte_range = s_info.byte_range.start..e_info.byte_range.end;
    let content_range = s_info.content_byte_range.start..e_info.content_byte_range.end;
    let renders_in_webview =
        always_webview || html_block_renders_in_webview(&state.markdown[content_range.clone()]);
    state.blocks.push(SyntaxBlock {
        start_line: sl,
        end_line: el,
        prefix_max_end_line: 0,
        in_blockquote,
        in_webview_html_block: false,
        byte_range,
        content_byte_range: content_range,
        kind: SyntaxBlockKind::HtmlBlock { renders_in_webview },
    });

    for ln in sl..=el {
        let Some(info) = state
            .line_index
            .line(ln)
            .filter(|i| !i.over_max_len && !i.is_blank)
        else {
            continue;
        };
        scan_html_block_fallback_line(info, renders_in_webview, in_blockquote, state);
    }
}

unsafe fn scan_html_block_fallback_line(
    info: &super::line_index::LineInfo,
    in_webview_html_block: bool,
    in_blockquote: bool,
    state: &mut CstBuildState<'_>,
) {
    let line_str = &state.markdown[info.content_byte_range.clone()];
    let mut synthetic = String::with_capacity(2 + line_str.len());
    synthetic.push_str("a ");
    synthetic.push_str(line_str);

    let parser = cmark_parser_new(cmark_syntax_options());
    if parser.is_null() {
        return;
    }
    attach_extensions(parser, DEFAULT_GFM_EXTENSIONS);
    cmark_parser_feed(parser, synthetic.as_ptr() as *const c_char, synthetic.len());
    let sub_doc = cmark_parser_finish(parser);
    let first_blk = cmark_node_first_child(sub_doc);
    let mut line_inlines = Vec::new();

    if !first_blk.is_null() && cmark_node_get_type(first_blk) == CMARK_NODE_PARAGRAPH {
        let syn_index = LineIndex::new(&synthetic, u32::MAX);
        let mut syn_mapper = BlockTextMapper::for_block(&synthetic, &syn_index, 1, 1, 0, 0, &[]);
        let mut syn_inlines = Vec::new();
        collect_children_inlines(
            first_blk,
            &mut syn_mapper,
            &syn_index,
            None,
            &mut syn_inlines,
        );
        let shift_base = info.content_byte_range.start;
        for inl in syn_inlines {
            if inl.full_bytes.start >= 2 {
                let map_r = |r: Range<usize>| {
                    (shift_base + r.start - 2)..(shift_base + r.end.saturating_sub(2))
                };
                let mut mapped = SyntaxInline::new(
                    state.line_index,
                    map_r(inl.full_bytes),
                    map_r(inl.open_bytes),
                    map_r(inl.inner_bytes),
                    map_r(inl.close_bytes),
                    inl.kind,
                );
                mapped.in_webview_html_block = in_webview_html_block;
                line_inlines.push(mapped);
            }
        }
    }
    cmark_node_free(sub_doc);
    cmark_parser_free(parser);

    let entry = BlockLineMapEntry {
        line_number: info.line_number,
        content_start_byte: info.content_byte_range.start,
        content_end_byte: info.content_byte_range.end,
        partial_tab_spaces: 0,
        over_max_len: false,
    };
    run_inline_postpasses(
        state.markdown,
        state.line_index,
        &[entry],
        &mut line_inlines,
    );
    for inl in &mut line_inlines {
        inl.in_webview_html_block = in_webview_html_block;
    }
    collect_single_range_inactive_whitespace(
        state.markdown,
        info.line_number,
        info.content_byte_range.clone(),
        &line_inlines,
        in_webview_html_block,
        &mut state.whitespace_spans,
    );
    state.inlines.extend(line_inlines);

    let lead_ws = info.first_nonspace_byte.max(info.content_byte_range.start);
    state.blocks.push(SyntaxBlock {
        start_line: info.line_number,
        end_line: info.line_number,
        prefix_max_end_line: 0,
        in_blockquote,
        in_webview_html_block,
        byte_range: info.byte_range.clone(),
        content_byte_range: info.content_byte_range.clone(),
        kind: SyntaxBlockKind::Paragraph {
            start_utf8_col: 1,
            lines: vec![ParagraphLineRecord {
                line_number: info.line_number,
                leading_ws_bytes: info.content_byte_range.start..lead_ws,
                leading_indent_cols: info.indent_cols.min(u32::from(u16::MAX)) as u16,
                body_bytes: info.content_byte_range.clone(),
                list_container: None,
            }],
        },
    });
}

unsafe fn visit_list_node(
    list_node: *mut CmarkNode,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    let is_ordered = cmark_node_get_list_type(list_node) == CMARK_ORDERED_LIST;
    let start_num = cmark_node_get_list_start(list_node).max(0) as u32;
    let delimiter = match cmark_node_get_list_delim(list_node) {
        CMARK_PERIOD_DELIM => Some('.'),
        CMARK_PAREN_DELIM => Some(')'),
        _ => None,
    };
    let is_tight = cmark_node_get_list_tight(list_node) != 0;

    let mut item = cmark_node_first_child(list_node);
    let mut idx = 0u32;
    while !item.is_null() {
        let sl = cmark_node_get_start_line(item).max(0) as u32;
        let el = cmark_node_get_end_line(item).max(0) as u32;
        let t_ptr = cmark_node_get_type_string(item);
        let is_task = !t_ptr.is_null() && CStr::from_ptr(t_ptr).to_bytes() == b"tasklist";
        let is_checked = is_task && cmark_gfm_extensions_get_tasklist_item_checked(item);

        let mut child_ctx = ctx.clone();
        if sl > 0 && el >= sl && !state.extension_leaf_mask[sl as usize] {
            let cfg = ListItemConfig {
                is_ordered,
                item_number: if is_ordered { start_num + idx } else { 0 },
                delimiter,
                is_tight,
                is_task,
                is_checked,
                bq_depth: ctx.bq_depth,
                parent_list_indents: ctx.list_indents.clone(),
            };
            if let Some(parsed) =
                build_list_item_block(state.markdown, state.line_index, sl, el, &cfg)
            {
                if let SyntaxBlockKind::ListItem { body_bytes, .. } = &parsed.block.kind {
                    if ctx.bq_depth == 0 {
                        state.list_start_lines[sl as usize] = Some(body_bytes.clone());
                    }
                }
                mark_covered(&mut state.covered_lines, sl, el);
                child_ctx.list_indents.push(parsed.total_item_indent_cols);
                state.blocks.push(parsed.block);
            }
        }
        walk_block_children(item, &child_ctx, state);
        idx += 1;
        item = cmark_node_next(item);
    }
}

unsafe fn visit_code_block_node(
    node: *mut CmarkNode,
    sl: u32,
    el: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    let (mut fl, mut fo, mut fc): (c_int, c_int, c_char) = (0, 0, 0);
    let is_fenced = cmark_node_get_fenced(node, &mut fl, &mut fo, &mut fc) != 0;
    if is_fenced {
        let info_str = cstr_string(cmark_node_get_fence_info(node));
        let lang = info_str.split_whitespace().next().unwrap_or("").to_string();
        if let Some(block) = build_fenced_code_block(
            state.markdown,
            state.line_index,
            sl,
            el,
            (fc as u8, fl.max(3) as usize, fo.max(0) as usize, lang),
            ctx.bq_depth,
            &ctx.list_indents,
        ) {
            mark_covered(&mut state.covered_lines, block.start_line, block.end_line);
            state.blocks.push(block);
        }
    } else if let Some(block) = build_indented_code_block(
        state.markdown,
        state.line_index,
        sl,
        el,
        ctx.bq_depth,
        &ctx.list_indents,
    ) {
        mark_covered(&mut state.covered_lines, block.start_line, block.end_line);
        state.blocks.push(block);
    }
}

unsafe fn visit_heading_node(
    node: *mut CmarkNode,
    sl: u32,
    mut el: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    if state.extension_leaf_mask[sl as usize] {
        return;
    }
    while el > sl && state.line_index.line(el).is_some_and(|i| i.is_blank) {
        el -= 1;
    }
    let Some(s_info) = state.line_index.line(sl) else {
        return;
    };
    let level = cmark_node_get_heading_level(node).clamp(1, 6) as u8;
    let raw_b = &state.markdown.as_bytes()[s_info.content_byte_range.clone()];
    let stripped = strip_line_containers(raw_b, ctx.bq_depth, &ctx.list_indents);
    let after_cont = &state.markdown[s_info.content_byte_range.start + stripped.content_start_byte
        ..s_info.content_byte_range.end];

    if el == sl {
        if s_info.over_max_len {
            return;
        }
        if let Some(parts) = parse_atx_slice(
            after_cont,
            s_info.content_byte_range.start + stripped.content_start_byte,
        ) {
            mark_covered(&mut state.covered_lines, sl, sl);
            let mut mapper = BlockTextMapper::for_block(
                state.markdown,
                state.line_index,
                sl,
                sl,
                parts.title_bytes.start,
                ctx.bq_depth,
                &ctx.list_indents,
            );
            mapper.block_end_byte = parts.title_bytes.end;
            if let Some(first) = mapper.lines.first_mut() {
                first.content_end_byte = parts.title_bytes.end;
            }
            let mut blk_inlines = Vec::new();
            collect_children_inlines(node, &mut mapper, state.line_index, None, &mut blk_inlines);
            run_inline_postpasses(
                state.markdown,
                state.line_index,
                &mapper.lines,
                &mut blk_inlines,
            );
            collect_single_range_inactive_whitespace(
                state.markdown,
                sl,
                parts.title_bytes.clone(),
                &blk_inlines,
                false,
                &mut state.whitespace_spans,
            );
            state.inlines.extend(blk_inlines);
            state.blocks.push(SyntaxBlock {
                start_line: sl,
                end_line: sl,
                prefix_max_end_line: 0,
                in_blockquote: ctx.bq_depth > 0,
                in_webview_html_block: false,
                byte_range: s_info.byte_range.clone(),
                content_byte_range: s_info.content_byte_range.clone(),
                kind: SyntaxBlockKind::AtxHeading {
                    level,
                    prefix_bytes: parts.prefix_bytes,
                    title_bytes: parts.title_bytes,
                    closing_bytes: parts.closing_bytes,
                    title: parts.title,
                },
            });
            return;
        }
    }

    visit_setext_heading_node(node, sl, el, level, ctx, state);
}

unsafe fn visit_setext_heading_node(
    node: *mut CmarkNode,
    sl: u32,
    el: u32,
    level: u8,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    if state.extension_leaf_mask[sl as usize] {
        return;
    }
    let actual_sl = peel_leading_link_ref_defs(sl, el.saturating_sub(1), ctx, state);
    if actual_sl >= el {
        emit_orphaned_setext_underline(el, ctx, state);
        return;
    }
    let (Some(ts_info), Some(u_info)) =
        (state.line_index.line(actual_sl), state.line_index.line(el))
    else {
        return;
    };
    if ts_info.over_max_len || u_info.over_max_len {
        return;
    }
    mark_covered(&mut state.covered_lines, actual_sl, el);
    let mut title_lines = Vec::new();
    for ln in actual_sl..el {
        if let Some(ti) = state.line_index.line(ln) {
            let lb = &state.markdown.as_bytes()[ti.content_byte_range.clone()];
            let st = strip_line_containers(lb, ctx.bq_depth, &ctx.list_indents);
            title_lines.push(SyntaxSubLine::SetextTitleLine {
                line_number: ln,
                content_bytes: (ti.content_byte_range.start + st.content_start_byte)
                    ..ti.content_byte_range.end,
            });
        }
    }
    let mut title = String::new();
    collect_plain_text(node, &mut title);
    let u_stripped = strip_line_containers(
        &state.markdown.as_bytes()[u_info.content_byte_range.clone()],
        ctx.bq_depth,
        &ctx.list_indents,
    );
    let underline_bytes = (u_info.content_byte_range.start + u_stripped.content_start_byte)
        ..u_info.content_byte_range.end;

    if actual_sl < el {
        let sc = cmark_node_get_start_column(node).max(1) as u32;
        let line1_start = ts_info.content_byte_range.start + (sc as usize - 1);
        let mut mapper = BlockTextMapper::for_block(
            state.markdown,
            state.line_index,
            actual_sl,
            el - 1,
            line1_start,
            ctx.bq_depth,
            &ctx.list_indents,
        );
        mapper.line_shift = actual_sl - sl;
        let mut blk_inlines = Vec::new();
        collect_children_inlines(node, &mut mapper, state.line_index, None, &mut blk_inlines);
        run_inline_postpasses(
            state.markdown,
            state.line_index,
            &mapper.lines,
            &mut blk_inlines,
        );
        for sub in &title_lines {
            if let SyntaxSubLine::SetextTitleLine {
                line_number,
                content_bytes,
            } = sub
            {
                collect_single_range_inactive_whitespace(
                    state.markdown,
                    *line_number,
                    content_bytes.clone(),
                    &blk_inlines,
                    false,
                    &mut state.whitespace_spans,
                );
            }
        }
        state.inlines.extend(blk_inlines);
    }

    state.blocks.push(SyntaxBlock {
        start_line: actual_sl,
        end_line: el,
        prefix_max_end_line: 0,
        in_blockquote: ctx.bq_depth > 0,
        in_webview_html_block: false,
        byte_range: ts_info.byte_range.start..u_info.byte_range.end,
        content_byte_range: ts_info.content_byte_range.start..u_info.content_byte_range.end,
        kind: SyntaxBlockKind::SetextHeading {
            level,
            title_lines,
            underline_line: el,
            underline_bytes,
            title: title.trim().to_string(),
        },
    });
}

fn is_thematic_break_slice(slice: &str) -> bool {
    let leading = slice.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 {
        return false;
    }
    let rest = slice[leading..].trim_end_matches([' ', '\t']);
    let Some(&marker) = rest.as_bytes().first() else {
        return false;
    };
    if !matches!(marker, b'-' | b'*' | b'_') {
        return false;
    }
    let mut count = 0usize;
    for b in rest.bytes() {
        if b == marker {
            count += 1;
        } else if b != b' ' && b != b'\t' {
            return false;
        }
    }
    count >= 3
}

fn try_promote_leading_thematic_break(
    ln: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) -> bool {
    let Some(info) = state.line_index.line(ln).filter(|i| !i.over_max_len) else {
        return false;
    };
    let raw = &state.markdown.as_bytes()[info.content_byte_range.clone()];
    let st = strip_line_containers(raw, ctx.bq_depth, &ctx.list_indents);
    if !st.all_containers_matched || st.partial_tab_spaces > 3 {
        return false;
    }
    let slice = &state.markdown
        [info.content_byte_range.start + st.content_start_byte..info.content_byte_range.end];
    if !is_thematic_break_slice(slice) {
        return false;
    }
    mark_covered(&mut state.covered_lines, ln, ln);
    state.blocks.push(SyntaxBlock {
        start_line: ln,
        end_line: ln,
        prefix_max_end_line: 0,
        in_blockquote: ctx.bq_depth > 0,
        in_webview_html_block: false,
        byte_range: info.byte_range.clone(),
        content_byte_range: info.content_byte_range.clone(),
        kind: SyntaxBlockKind::ThematicBreak,
    });
    true
}

fn emit_orphaned_setext_underline(el: u32, ctx: &ContainerCtx, state: &mut CstBuildState<'_>) {
    if try_promote_leading_thematic_break(el, ctx, state) {
        return;
    }
    let Some(u_info) = state.line_index.line(el).filter(|i| !i.over_max_len) else {
        return;
    };
    let raw_u = &state.markdown.as_bytes()[u_info.content_byte_range.clone()];
    let st = strip_line_containers(raw_u, ctx.bq_depth, &ctx.list_indents);
    let line_start = u_info.content_byte_range.start + st.content_start_byte;
    let mapper = BlockTextMapper::for_block(
        state.markdown,
        state.line_index,
        el,
        el,
        line_start,
        ctx.bq_depth,
        &ctx.list_indents,
    );
    emit_paragraph_segment(
        el,
        el,
        (st.content_start_byte + 1) as u32,
        ctx,
        &mapper,
        &[],
        state,
    );
}

unsafe fn visit_table_node(
    node: *mut CmarkNode,
    sl: u32,
    el: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    if state.extension_leaf_mask[sl as usize] {
        return;
    }
    let (Some(s_info), Some(e_info)) = (state.line_index.line(sl), state.line_index.line(el))
    else {
        return;
    };
    mark_covered(&mut state.covered_lines, sl, el);
    let table_sc = cmark_node_get_start_column(node).max(1) as u32;
    let cols = cmark_gfm_extensions_get_table_columns(node) as usize;
    let align_ptr = cmark_gfm_extensions_get_table_alignments(node);
    let mut alignments = Vec::with_capacity(cols);
    if !align_ptr.is_null() && cols > 0 {
        for &b in std::slice::from_raw_parts(align_ptr, cols) {
            alignments.push(TableColumnAlignment::from_cmark_byte(b));
        }
    }

    let mut rows = Vec::with_capacity((el - sl + 1) as usize);
    let mut row_node = cmark_node_first_child(node);
    let mut body_idx = 0u32;

    for ln in sl..=el {
        let Some(r_info) = state.line_index.line(ln) else {
            continue;
        };
        let (row_start_byte, row_first_nonspace_byte) =
            if ctx.bq_depth > 0 || !ctx.list_indents.is_empty() {
                let raw_line = &state.markdown.as_bytes()[r_info.content_byte_range.clone()];
                let stripped = strip_line_containers(raw_line, ctx.bq_depth, &ctx.list_indents);
                if ln == sl && !stripped.all_containers_matched {
                    let sc_byte = super::editing::snap_boundary_left(
                        state.markdown,
                        (r_info.content_byte_range.start + (table_sc as usize - 1))
                            .min(r_info.content_byte_range.end),
                    );
                    (sc_byte, sc_byte)
                } else {
                    (
                        r_info.content_byte_range.start + stripped.content_start_byte,
                        r_info.content_byte_range.start + stripped.first_nonspace_byte,
                    )
                }
            } else {
                (r_info.byte_range.start, r_info.first_nonspace_byte)
            };
        let content_line = &state.markdown[row_start_byte..r_info.content_byte_range.end];
        let is_sep = ln == sl + 1;
        let is_header = !is_sep
            && !row_node.is_null()
            && cmark_gfm_extensions_get_table_row_is_header(row_node) != 0;
        let mut row_spans = parse_table_row_spans(
            content_line,
            row_start_byte,
            r_info.byte_range.end,
            ln,
            (is_header, is_sep, body_idx),
        );
        if row_start_byte > r_info.byte_range.start {
            row_spans.line_bytes.start = r_info.byte_range.start;
            row_spans.content_bytes.start = r_info.content_byte_range.start;
        }
        if !is_header && !is_sep {
            body_idx += 1;
        }
        if !is_sep && !row_node.is_null() {
            if !r_info.over_max_len {
                collect_table_row_inlines(
                    row_node,
                    &row_spans,
                    table_sc,
                    row_first_nonspace_byte,
                    state,
                );
            }
            row_node = cmark_node_next(row_node);
        }
        rows.push(row_spans);
    }

    state.blocks.push(SyntaxBlock {
        start_line: sl,
        end_line: el,
        prefix_max_end_line: 0,
        in_blockquote: ctx.bq_depth > 0,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Table { alignments, rows },
    });
}

unsafe fn collect_table_row_inlines(
    row_node: *mut CmarkNode,
    row_spans: &super::syntax::SyntaxTableRow,
    table_sc: u32,
    row_first_nonspace_byte: usize,
    state: &mut CstBuildState<'_>,
) {
    let mut cell_node = cmark_node_first_child(row_node);
    let mut cell_idx = 0usize;
    while !cell_node.is_null() && cell_idx < row_spans.cells.len() {
        let cell_span = &row_spans.cells[cell_idx];
        if !cell_span.content_bytes.is_empty() {
            let mut mapper = BlockTextMapper::for_table_cell(
                state.markdown,
                row_spans.line_number,
                cell_span.content_bytes.clone(),
                table_sc,
                row_first_nonspace_byte,
                false,
            );
            let mut cell_inlines = Vec::new();
            collect_children_inlines(
                cell_node,
                &mut mapper,
                state.line_index,
                None,
                &mut cell_inlines,
            );
            run_inline_postpasses(
                state.markdown,
                state.line_index,
                &mapper.lines,
                &mut cell_inlines,
            );
            for inl in &mut cell_inlines {
                inl.in_table_cell = true;
            }
            collect_single_range_inactive_whitespace(
                state.markdown,
                row_spans.line_number,
                cell_span.content_bytes.clone(),
                &cell_inlines,
                false,
                &mut state.whitespace_spans,
            );
            state.inlines.extend(cell_inlines);
        }
        cell_idx += 1;
        cell_node = cmark_node_next(cell_node);
    }
}

unsafe fn visit_paragraph_node(
    node: *mut CmarkNode,
    sl: u32,
    el: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    let actual_sl = peel_leading_link_ref_defs(sl, el, ctx, state);
    if actual_sl > el {
        return;
    }
    let Some(first_info) = state.line_index.line(actual_sl) else {
        return;
    };
    let sc = cmark_node_get_start_column(node).max(1) as u32;
    let (line1_start, start_utf8_col) = if actual_sl == sl {
        (first_info.content_byte_range.start + (sc as usize - 1), sc)
    } else {
        let lb = &state.markdown.as_bytes()[first_info.content_byte_range.clone()];
        let st = strip_line_containers(lb, ctx.bq_depth, &ctx.list_indents);
        (
            first_info.content_byte_range.start + st.content_start_byte,
            (st.content_start_byte + 1) as u32,
        )
    };

    let mut mapper = BlockTextMapper::for_block(
        state.markdown,
        state.line_index,
        actual_sl,
        el,
        line1_start,
        ctx.bq_depth,
        &ctx.list_indents,
    );
    mapper.line_shift = actual_sl - sl;
    let mut raw_cmark_inlines = Vec::new();
    collect_children_inlines(
        node,
        &mut mapper,
        state.line_index,
        None,
        &mut raw_cmark_inlines,
    );

    let mut seg_start: Option<u32> = None;
    for ln in actual_sl..=el {
        if !state.extension_leaf_mask[ln as usize] {
            seg_start.get_or_insert(ln);
        } else if let Some(ss) = seg_start.take() {
            let col = if ss == actual_sl {
                start_utf8_col
            } else {
                line_start_col(ss, ctx, state)
            };
            emit_paragraph_segment(ss, ln - 1, col, ctx, &mapper, &raw_cmark_inlines, state);
        }
    }
    if let Some(ss) = seg_start {
        let col = if ss == actual_sl {
            start_utf8_col
        } else {
            line_start_col(ss, ctx, state)
        };
        emit_paragraph_segment(ss, el, col, ctx, &mapper, &raw_cmark_inlines, state);
    }
}

fn line_start_col(ln: u32, ctx: &ContainerCtx, state: &CstBuildState<'_>) -> u32 {
    let Some(info) = state.line_index.line(ln) else {
        return 1;
    };
    let lb = &state.markdown.as_bytes()[info.content_byte_range.clone()];
    let st = strip_line_containers(lb, ctx.bq_depth, &ctx.list_indents);
    (st.content_start_byte + 1) as u32
}

fn emit_paragraph_segment(
    mut seg_sl: u32,
    seg_el: u32,
    mut start_utf8_col: u32,
    ctx: &ContainerCtx,
    mapper: &BlockTextMapper<'_>,
    raw_cmark_inlines: &[SyntaxInline],
    state: &mut CstBuildState<'_>,
) {
    while seg_sl <= seg_el {
        if try_promote_leading_thematic_break(seg_sl, ctx, state) {
            seg_sl += 1;
            if seg_sl <= seg_el {
                start_utf8_col = line_start_col(seg_sl, ctx, state);
            }
            continue;
        }
        if let Some(table_end) =
            try_promote_paragraph_to_table(seg_sl, seg_el, ctx, raw_cmark_inlines, state)
        {
            mark_covered(&mut state.covered_lines, seg_sl, table_end);
            seg_sl = table_end + 1;
            if seg_sl <= seg_el {
                start_utf8_col = line_start_col(seg_sl, ctx, state);
            }
            continue;
        }
        break;
    }
    if seg_sl > seg_el {
        return;
    }

    let (Some(s_info), Some(e_info)) =
        (state.line_index.line(seg_sl), state.line_index.line(seg_el))
    else {
        return;
    };
    mark_covered(&mut state.covered_lines, seg_sl, seg_el);
    state.paragraphs.push(MarkdownParagraphSpan {
        start_line: seg_sl,
        end_line: seg_el,
        start_utf8_col,
    });

    let entries: Vec<_> = mapper
        .lines
        .iter()
        .filter(|e| e.line_number >= seg_sl && e.line_number <= seg_el)
        .cloned()
        .collect();
    let mut seg_inlines: Vec<SyntaxInline> = raw_cmark_inlines
        .iter()
        .filter(|inl| inl.start_line >= seg_sl && inl.end_line <= seg_el)
        .cloned()
        .collect();
    run_inline_postpasses(state.markdown, state.line_index, &entries, &mut seg_inlines);

    let (prose_slices, para_lines) = build_paragraph_line_slices(seg_sl, seg_el, state);
    collect_paragraph_whitespace(
        state.markdown,
        &prose_slices,
        &seg_inlines,
        false,
        &mut state.whitespace_spans,
    );
    state.inlines.extend(seg_inlines);
    state.blocks.push(SyntaxBlock {
        start_line: seg_sl,
        end_line: seg_el,
        prefix_max_end_line: 0,
        in_blockquote: ctx.bq_depth > 0,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Paragraph {
            start_utf8_col,
            lines: para_lines,
        },
    });
}

fn build_paragraph_line_slices(
    seg_sl: u32,
    seg_el: u32,
    state: &CstBuildState<'_>,
) -> (Vec<ProseLineSlice>, Vec<ParagraphLineRecord>) {
    let mut prose_slices = Vec::with_capacity((seg_el - seg_sl + 1) as usize);
    let mut para_lines = Vec::new();
    for ln in seg_sl..=seg_el {
        let Some(info) = state.line_index.line(ln) else {
            continue;
        };
        if let Some((nest, bq_body, has_inner_atx)) =
            state.blockquote_prose_lines[ln as usize].clone()
        {
            prose_slices.push(ProseLineSlice {
                line_number: ln,
                kind: if has_inner_atx {
                    ProseLineKind::NonProse
                } else {
                    ProseLineKind::Blockquote(nest)
                },
                prose_bytes: bq_body,
                content_bytes: info.content_byte_range.clone(),
                line_bytes: info.byte_range.clone(),
                over_max_len: info.over_max_len,
            });
        } else if let Some(list_body) = state.list_start_lines[ln as usize].clone() {
            prose_slices.push(ProseLineSlice {
                line_number: ln,
                kind: ProseLineKind::ListItem,
                prose_bytes: list_body,
                content_bytes: info.content_byte_range.clone(),
                line_bytes: info.byte_range.clone(),
                over_max_len: info.over_max_len,
            });
        } else {
            let lead_end = info.first_nonspace_byte.max(info.content_byte_range.start);
            prose_slices.push(ProseLineSlice {
                line_number: ln,
                kind: ProseLineKind::Paragraph,
                prose_bytes: info.content_byte_range.clone(),
                content_bytes: info.content_byte_range.clone(),
                line_bytes: info.byte_range.clone(),
                over_max_len: info.over_max_len,
            });
            if !info.over_max_len {
                para_lines.push(ParagraphLineRecord {
                    line_number: ln,
                    leading_ws_bytes: info.content_byte_range.start..lead_end,
                    leading_indent_cols: info.indent_cols.min(u32::from(u16::MAX)) as u16,
                    body_bytes: info.content_byte_range.clone(),
                    list_container: None,
                });
            }
        }
    }
    (prose_slices, para_lines)
}

fn try_promote_paragraph_to_table(
    seg_sl: u32,
    seg_el: u32,
    ctx: &ContainerCtx,
    raw_cmark_inlines: &[SyntaxInline],
    state: &mut CstBuildState<'_>,
) -> Option<u32> {
    if ctx.bq_depth > 0 || !ctx.list_indents.is_empty() || seg_sl >= seg_el {
        return None;
    }
    let s_info = state.line_index.line(seg_sl).filter(|i| !i.over_max_len)?;
    let first_line = &state.markdown[s_info.content_byte_range.clone()];

    let d_info = state
        .line_index
        .line(seg_sl + 1)
        .filter(|i| !i.over_max_len)?;
    let second_line = &state.markdown[d_info.content_byte_range.clone()];
    if !is_gfm_table_candidate_line(first_line)
        || is_gfm_table_delimiter_row(first_line)
        || !is_gfm_table_delimiter_row(second_line)
        || split_gfm_table_cells(first_line).len() != split_gfm_table_cells(second_line).len()
    {
        return None;
    }

    let alignments = parse_delimiter_alignments(second_line);
    let mut rows = Vec::new();
    let mut body_idx = 0u32;
    let mut table_end_ln = seg_sl + 1;
    for ln in seg_sl..=seg_el {
        let Some(r_info) = state.line_index.line(ln).filter(|i| !i.over_max_len) else {
            break;
        };
        let r_str = &state.markdown[r_info.content_byte_range.clone()];
        if ln > seg_sl + 1 && !is_gfm_table_candidate_line(r_str) {
            break;
        }
        table_end_ln = ln;
        let is_hdr = ln == seg_sl;
        let is_sep = ln == seg_sl + 1;
        let row = parse_table_row_spans(
            r_str,
            r_info.byte_range.start,
            r_info.byte_range.end,
            ln,
            (is_hdr, is_sep, body_idx),
        );
        if !is_hdr && !is_sep {
            body_idx += 1;
        }
        if !is_sep {
            emit_promoted_row_inlines(&row, raw_cmark_inlines, state);
        }
        rows.push(row);
    }

    let e_info = state.line_index.line(table_end_ln)?;
    state.blocks.push(SyntaxBlock {
        start_line: seg_sl,
        end_line: table_end_ln,
        prefix_max_end_line: 0,
        in_blockquote: false,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Table { alignments, rows },
    });
    Some(table_end_ln)
}

fn emit_promoted_row_inlines(
    row: &super::syntax::SyntaxTableRow,
    raw_cmark_inlines: &[SyntaxInline],
    state: &mut CstBuildState<'_>,
) {
    for cell in &row.cells {
        if cell.content_bytes.is_empty() {
            continue;
        }
        let mut cell_inls: Vec<SyntaxInline> = raw_cmark_inlines
            .iter()
            .filter(|inl| {
                inl.full_bytes.start >= cell.content_bytes.start
                    && inl.full_bytes.end <= cell.content_bytes.end
            })
            .cloned()
            .collect();
        let entry = BlockLineMapEntry {
            line_number: row.line_number,
            content_start_byte: cell.content_bytes.start,
            content_end_byte: cell.content_bytes.end,
            partial_tab_spaces: 0,
            over_max_len: false,
        };
        run_inline_postpasses(state.markdown, state.line_index, &[entry], &mut cell_inls);
        for inl in &mut cell_inls {
            inl.in_table_cell = true;
        }
        collect_single_range_inactive_whitespace(
            state.markdown,
            row.line_number,
            cell.content_bytes.clone(),
            &cell_inls,
            false,
            &mut state.whitespace_spans,
        );
        state.inlines.extend(cell_inls);
    }
}

fn peel_leading_link_ref_defs(
    mut cur_ln: u32,
    max_ln: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) -> u32 {
    while cur_ln <= max_ln && !state.extension_leaf_mask[cur_ln as usize] {
        let Some((def_end, block)) = try_parse_link_ref_def(
            state.markdown,
            state.line_index,
            cur_ln,
            max_ln,
            ctx.bq_depth,
            &ctx.list_indents,
        ) else {
            break;
        };
        mark_covered(&mut state.covered_lines, cur_ln, def_end);
        state.blocks.push(block);
        cur_ln = def_end + 1;
    }
    cur_ln
}

fn collect_standalone_link_ref_defs(state: &mut CstBuildState<'_>) {
    let total = state.line_index.line_count() as u32;
    let mut ln = 1u32;
    while ln <= total {
        if state.covered_lines[ln as usize] || state.extension_leaf_mask[ln as usize] {
            ln += 1;
            continue;
        }
        let Some(info) = state.line_index.line(ln) else {
            ln += 1;
            continue;
        };
        if info.is_blank || info.over_max_len {
            ln += 1;
            continue;
        }
        let mut max_free = ln;
        while max_free < total
            && !state.covered_lines[(max_free + 1) as usize]
            && !state.extension_leaf_mask[(max_free + 1) as usize]
        {
            max_free += 1;
        }
        if let Some((def_end, block)) =
            try_parse_link_ref_def(state.markdown, state.line_index, ln, max_free, 0, &[])
        {
            mark_covered(&mut state.covered_lines, ln, def_end);
            state.blocks.push(block);
            ln = def_end + 1;
            continue;
        }
        ln += 1;
    }
}

fn mark_covered(covered: &mut [bool], start_ln: u32, end_ln: u32) {
    for ln in start_ln..=end_ln {
        if let Some(slot) = covered.get_mut(ln as usize) {
            *slot = true;
        }
    }
}

type RawSyntaxParts = (
    Vec<MarkdownParagraphSpan>,
    Vec<SyntaxBlock>,
    Vec<SyntaxInline>,
    Vec<SyntaxWhitespaceSpan>,
);

fn finalize_syntax_document(
    markdown: &str,
    line_index: LineIndex,
    (mut paragraphs, mut blocks, mut inlines, mut whitespace_spans): RawSyntaxParts,
) -> MarkdownSyntaxDocument {
    blocks.sort_by(|a, b| {
        a.start_line
            .cmp(&b.start_line)
            .then_with(|| a.byte_range.start.cmp(&b.byte_range.start))
            .then_with(|| block_kind_sort_rank(&a.kind).cmp(&block_kind_sort_rank(&b.kind)))
    });
    assign_list_continuation_specs(markdown, &line_index, &mut blocks);
    compute_block_prefix_max(&mut blocks);

    paragraphs.sort_by_key(|p| p.start_line);

    whitespace_spans.sort_by_key(|ws| (ws.line_number, ws.byte_range.start));
    let mut soft_break_lines = vec![false; line_index.line_count() + 2];
    for ws in &whitespace_spans {
        if ws.kind == SyntaxWhitespaceKind::SoftLineBreak && !ws.in_webview_html_block {
            if let Some(slot) = soft_break_lines.get_mut(ws.line_number as usize) {
                *slot = true;
            }
        }
    }

    for inl in &mut inlines {
        inl.is_multiline_soft_joined = (inl.start_line..inl.end_line)
            .all(|ln| soft_break_lines.get(ln as usize).copied().unwrap_or(false));
    }
    inlines.sort_by(|a, b| {
        a.start_line
            .cmp(&b.start_line)
            .then_with(|| a.full_bytes.start.cmp(&b.full_bytes.start))
            .then_with(|| Reverse(a.full_bytes.end).cmp(&Reverse(b.full_bytes.end)))
    });
    compute_inline_prefix_max(&mut inlines);

    let checkpoints = compute_checkpoints(&line_index, &blocks);
    MarkdownSyntaxDocument {
        line_index,
        checkpoints,
        paragraphs,
        blocks,
        inlines,
        whitespace_spans,
    }
}

/// Propagates `previousListTextIndent` line-to-line (matching `MarkdownStylePass` exactly) onto
/// top-level `ParagraphLineRecord`s with `leading_indent_cols >= 2` and `FencedCode` openings.
fn assign_list_continuation_specs(
    markdown: &str,
    line_index: &LineIndex,
    blocks: &mut [SyntaxBlock],
) {
    let total = line_index.line_count();
    let mut list_on_line: Vec<Option<ListIndentSpec>> = vec![None; total + 2];
    let mut clears_list: Vec<bool> = vec![false; total + 2];

    for info in line_index.lines() {
        if info.is_blank || info.over_max_len {
            clears_list[info.line_number as usize] = true;
        }
        let line_str = &markdown[info.content_byte_range.clone()];
        if parse_blockquote_prefix(line_str).is_some() {
            clears_list[info.line_number as usize] = true;
        }
    }

    for blk in blocks.iter() {
        if blk.in_blockquote || blk.in_webview_html_block {
            continue;
        }
        match &blk.kind {
            SyntaxBlockKind::ListItem {
                is_ordered,
                is_task,
                nest_level,
                indent_cols,
                ..
            } => {
                list_on_line[blk.start_line as usize] = Some(ListIndentSpec {
                    indent_cols: *indent_cols,
                    nest_level: *nest_level,
                    is_ordered: *is_ordered,
                    is_task: *is_task,
                });
            }
            SyntaxBlockKind::Paragraph { .. } | SyntaxBlockKind::FencedCode { .. } => {}
            _ => {
                for ln in blk.start_line..=blk.end_line {
                    if let Some(slot) = clears_list.get_mut(ln as usize) {
                        *slot = true;
                    }
                }
            }
        }
    }

    let mut active_by_line: Vec<Option<ListIndentSpec>> = vec![None; total + 2];
    let mut cur_list: Option<ListIndentSpec> = None;
    for ln in 1..=(total as u32) {
        let idx = ln as usize;
        if let Some(new_spec) = list_on_line[idx] {
            active_by_line[idx] = Some(new_spec);
            cur_list = Some(new_spec);
        } else if clears_list[idx] {
            cur_list = None;
        } else if let Some(info) = line_index.line(ln) {
            if info.indent_cols >= 2 {
                active_by_line[idx] = cur_list;
            } else {
                cur_list = None;
            }
        }
    }

    for blk in blocks.iter_mut() {
        if blk.in_blockquote || blk.in_webview_html_block {
            continue;
        }
        match &mut blk.kind {
            SyntaxBlockKind::Paragraph { lines, .. } => {
                for pl in lines.iter_mut() {
                    if pl.leading_indent_cols >= 2 {
                        pl.list_container = active_by_line[pl.line_number as usize];
                    }
                }
            }
            SyntaxBlockKind::FencedCode { enclosing_list, .. } => {
                *enclosing_list = active_by_line[blk.start_line as usize];
            }
            _ => {}
        }
    }
}

const fn block_kind_sort_rank(kind: &SyntaxBlockKind) -> u8 {
    match kind {
        SyntaxBlockKind::Blockquote { .. } => 0,
        SyntaxBlockKind::ListItem { .. } => 1,
        _ => 2,
    }
}

fn compute_checkpoints(line_index: &LineIndex, blocks: &[SyntaxBlock]) -> Vec<MarkdownCheckpoint> {
    let mut multi_leaf_mask = vec![false; line_index.line_count() + 2];
    for block in blocks {
        if block.in_webview_html_block {
            continue;
        }
        let is_multi_leaf = matches!(
            block.kind,
            SyntaxBlockKind::SetextHeading { .. }
                | SyntaxBlockKind::FencedCode { .. }
                | SyntaxBlockKind::IndentedCode { .. }
                | SyntaxBlockKind::DisplayMath { .. }
                | SyntaxBlockKind::RawSvgBlock { .. }
                | SyntaxBlockKind::HtmlBlock { .. }
                | SyntaxBlockKind::LinkRefDef { .. }
                | SyntaxBlockKind::Table { .. }
        );
        if is_multi_leaf {
            for ln in block.start_line..=block.end_line {
                if let Some(slot) = multi_leaf_mask.get_mut(ln as usize) {
                    *slot = true;
                }
            }
        }
    }

    let mut checkpoints = Vec::new();
    for info in line_index.lines() {
        if info.is_blank && !info.over_max_len && !multi_leaf_mask[info.line_number as usize] {
            checkpoints.push(MarkdownCheckpoint {
                line_number: info.line_number,
                byte_offset: info.byte_range.start,
                utf16_offset: info.utf16_range.loc,
            });
        }
    }
    checkpoints
}

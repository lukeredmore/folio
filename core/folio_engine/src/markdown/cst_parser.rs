use std::cmp::Reverse;
use std::ffi::CStr;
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
    build_list_item_block, is_closing_fence_after_containers, parse_atx_slice,
    prescan_display_math_and_svg_blocks, try_parse_link_ref_def, ListItemConfig,
};
use super::cst_inlines::{
    collect_children_inlines, collect_plain_text, cstr_string, BlockTextMapper,
};
use super::cst_postpass::{collect_paragraph_whitespace, run_inline_postpasses};
use super::html_block_classify::html_block_renders_in_webview;
use super::line_index::{strip_line_containers, LineIndex, DEFAULT_MAX_STYLED_LINE_UTF16_LEN};
use super::syntax::{
    compute_block_prefix_max, compute_inline_prefix_max, MarkdownCheckpoint,
    MarkdownSyntaxDocument, SyntaxBlock, SyntaxBlockKind, SyntaxInline, SyntaxSubLine,
    SyntaxWhitespaceSpan, TableColumnAlignment,
};
use super::tables::{
    is_gfm_table_candidate_line, is_gfm_table_delimiter_row, mask_table_pipes_for_cmark,
    parse_delimiter_alignments, parse_table_row_spans, split_gfm_table_cells,
};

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
    blocks: Vec<SyntaxBlock>,
    inlines: Vec<SyntaxInline>,
    whitespace_spans: Vec<SyntaxWhitespaceSpan>,
}

#[must_use]
pub fn parse_markdown_syntax_default(markdown: &str) -> MarkdownSyntaxDocument {
    parse_markdown_syntax(markdown, false, DEFAULT_MAX_STYLED_LINE_UTF16_LEN)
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
            blocks: Vec::new(),
            inlines: Vec::new(),
            whitespace_spans: Vec::new(),
        };
    }
    if source_code_mode {
        return parse_source_code_mode_headings(markdown, line_index);
    }

    ensure_cmark_gfm_initialized();
    let masked = mask_table_pipes_for_cmark(markdown, &line_index);
    let total_lines = line_index.line_count();
    let mut state = CstBuildState {
        markdown,
        line_index: &line_index,
        extension_leaf_mask: vec![false; total_lines + 2],
        covered_lines: vec![false; total_lines + 2],
        blocks: Vec::new(),
        inlines: Vec::new(),
        whitespace_spans: Vec::new(),
    };

    {
        let _guard = CMARK_LOCK
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        unsafe {
            let options = CMARK_OPT_DEFAULT
                | CMARK_OPT_UNSAFE
                | CMARK_OPT_FOOTNOTES
                | CMARK_OPT_SOURCEPOS
                | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE;
            let parser = cmark_parser_new(options);
            if !parser.is_null() {
                attach_extensions(parser, DEFAULT_GFM_EXTENSIONS);
                cmark_parser_feed(parser, masked.as_ptr() as *const c_char, masked.len());
                let doc = cmark_parser_finish(parser);
                let code_or_html_mask = collect_code_and_html_mask(doc, markdown, &line_index);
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
    let parts = (state.blocks, state.inlines, state.whitespace_spans);
    finalize_syntax_document(line_index, parts)
}

fn parse_source_code_mode_headings(
    markdown: &str,
    line_index: LineIndex,
) -> MarkdownSyntaxDocument {
    let mut blocks = Vec::new();
    let mut in_fence: Option<(u8, usize)> = None;
    for info in line_index.lines() {
        let line = &markdown[info.content_byte_range.clone()];
        if let Some((f_ch, f_len)) = in_fence {
            if is_closing_fence_after_containers(line.as_bytes(), 0, &[], f_ch, f_len) {
                in_fence = None;
            }
            continue;
        }
        if let Some((f_ch, f_len)) = detect_source_mode_fence(line) {
            in_fence = Some((f_ch, f_len));
            continue;
        }
        if let Some(parts) = parse_atx_slice(line, info.content_byte_range.start) {
            blocks.push(SyntaxBlock {
                start_line: info.line_number,
                end_line: info.line_number,
                prefix_max_end_line: info.line_number,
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
        }
    }
    compute_block_prefix_max(&mut blocks);
    MarkdownSyntaxDocument {
        line_index,
        checkpoints: Vec::new(),
        blocks,
        inlines: Vec::new(),
        whitespace_spans: Vec::new(),
    }
}

fn detect_source_mode_fence(line: &str) -> Option<(u8, usize)> {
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
    Some((first, len))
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
                    .starts_with("<svg")
            });
            if !starts_svg {
                for ln in sl..=el {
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
                if let Some(info) = state.line_index.line(sl) {
                    mark_covered(&mut state.covered_lines, sl, sl);
                    state.blocks.push(SyntaxBlock {
                        start_line: sl,
                        end_line: sl,
                        prefix_max_end_line: 0,
                        byte_range: info.byte_range.clone(),
                        content_byte_range: info.content_byte_range.clone(),
                        kind: SyntaxBlockKind::ThematicBreak,
                    });
                }
            }
        }
        CMARK_NODE_HTML_BLOCK => {
            if !state.extension_leaf_mask[sl as usize] {
                if let (Some(s_info), Some(e_info)) =
                    (state.line_index.line(sl), state.line_index.line(el))
                {
                    mark_covered(&mut state.covered_lines, sl, el);
                    let byte_range = s_info.byte_range.start..e_info.byte_range.end;
                    let content_range =
                        s_info.content_byte_range.start..e_info.content_byte_range.end;
                    let renders_in_webview =
                        html_block_renders_in_webview(&state.markdown[content_range.clone()]);
                    state.blocks.push(SyntaxBlock {
                        start_line: sl,
                        end_line: el,
                        prefix_max_end_line: 0,
                        byte_range,
                        content_byte_range: content_range,
                        kind: SyntaxBlockKind::HtmlBlock { renders_in_webview },
                    });
                }
            }
        }
        CMARK_NODE_PARAGRAPH => visit_paragraph_node(node, sl, el, ctx, state),
        CMARK_NODE_FOOTNOTE_DEFINITION => walk_block_children(node, ctx, state),
        _ => {
            let t_ptr = cmark_node_get_type_string(node);
            if !t_ptr.is_null() && CStr::from_ptr(t_ptr).to_bytes() == b"table" {
                visit_table_node(node, sl, el, state);
            }
        }
    }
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
    el: u32,
    ctx: &ContainerCtx,
    state: &mut CstBuildState<'_>,
) {
    if state.extension_leaf_mask[sl as usize] {
        return;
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
            state.inlines.extend(blk_inlines);
            state.blocks.push(SyntaxBlock {
                start_line: sl,
                end_line: sl,
                prefix_max_end_line: 0,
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
    let actual_sl = peel_leading_link_ref_defs(sl, el.saturating_sub(1), ctx, state);
    let (Some(ts_info), Some(u_info)) =
        (state.line_index.line(actual_sl), state.line_index.line(el))
    else {
        return;
    };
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
        state.inlines.extend(blk_inlines);
    }

    state.blocks.push(SyntaxBlock {
        start_line: actual_sl,
        end_line: el,
        prefix_max_end_line: 0,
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

unsafe fn visit_table_node(node: *mut CmarkNode, sl: u32, el: u32, state: &mut CstBuildState<'_>) {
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
        let content_line = &state.markdown[r_info.content_byte_range.clone()];
        let is_sep = ln == sl + 1;
        let is_header = !is_sep
            && !row_node.is_null()
            && cmark_gfm_extensions_get_table_row_is_header(row_node) != 0;
        let row_spans = parse_table_row_spans(
            content_line,
            r_info.byte_range.start,
            r_info.byte_range.end,
            ln,
            (is_header, is_sep, body_idx),
        );
        if !is_header && !is_sep {
            body_idx += 1;
        }
        if !is_sep && !row_node.is_null() {
            collect_table_row_inlines(
                row_node,
                &row_spans,
                table_sc,
                r_info.first_nonspace_byte,
                state,
            );
            row_node = cmark_node_next(row_node);
        }
        rows.push(row_spans);
    }

    state.blocks.push(SyntaxBlock {
        start_line: sl,
        end_line: el,
        prefix_max_end_line: 0,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Table {
            is_tentative_single_row: false,
            alignments,
            rows,
        },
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
    let line1_start = if actual_sl == sl {
        first_info.content_byte_range.start + (sc as usize - 1)
    } else {
        let lb = &state.markdown.as_bytes()[first_info.content_byte_range.clone()];
        let st = strip_line_containers(lb, ctx.bq_depth, &ctx.list_indents);
        first_info.content_byte_range.start + st.content_start_byte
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
            emit_paragraph_segment(ss, ln - 1, ctx, &mapper, &raw_cmark_inlines, state);
        }
    }
    if let Some(ss) = seg_start {
        emit_paragraph_segment(ss, el, ctx, &mapper, &raw_cmark_inlines, state);
    }
}

fn emit_paragraph_segment(
    seg_sl: u32,
    seg_el: u32,
    ctx: &ContainerCtx,
    mapper: &BlockTextMapper<'_>,
    raw_cmark_inlines: &[SyntaxInline],
    state: &mut CstBuildState<'_>,
) {
    let (Some(s_info), Some(e_info)) =
        (state.line_index.line(seg_sl), state.line_index.line(seg_el))
    else {
        return;
    };
    mark_covered(&mut state.covered_lines, seg_sl, seg_el);

    if try_promote_paragraph_to_table(seg_sl, seg_el, ctx, raw_cmark_inlines, state) {
        return;
    }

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
    collect_paragraph_whitespace(
        state.markdown,
        state.line_index,
        &entries,
        &seg_inlines,
        &mut state.whitespace_spans,
    );
    state.inlines.extend(seg_inlines);
    state.blocks.push(SyntaxBlock {
        start_line: seg_sl,
        end_line: seg_el,
        prefix_max_end_line: 0,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Paragraph,
    });
}

fn try_promote_paragraph_to_table(
    seg_sl: u32,
    seg_el: u32,
    ctx: &ContainerCtx,
    raw_cmark_inlines: &[SyntaxInline],
    state: &mut CstBuildState<'_>,
) -> bool {
    if ctx.bq_depth > 0 || !ctx.list_indents.is_empty() {
        return false;
    }
    let Some(s_info) = state.line_index.line(seg_sl) else {
        return false;
    };
    let first_line = &state.markdown[s_info.content_byte_range.clone()];
    let trimmed_first = first_line.trim();

    if seg_sl == seg_el {
        if !(trimmed_first.starts_with('|')
            && trimmed_first.ends_with('|')
            && trimmed_first.len() >= 3)
        {
            return false;
        }
        let row = parse_table_row_spans(
            first_line,
            s_info.byte_range.start,
            s_info.byte_range.end,
            seg_sl,
            (true, false, 0),
        );
        emit_promoted_row_inlines(&row, raw_cmark_inlines, state);
        let alignments = vec![TableColumnAlignment::None; row.cells.len()];
        state.blocks.push(SyntaxBlock {
            start_line: seg_sl,
            end_line: seg_el,
            prefix_max_end_line: 0,
            byte_range: s_info.byte_range.clone(),
            content_byte_range: s_info.content_byte_range.clone(),
            kind: SyntaxBlockKind::Table {
                is_tentative_single_row: true,
                alignments,
                rows: vec![row],
            },
        });
        return true;
    }

    let Some(d_info) = state.line_index.line(seg_sl + 1) else {
        return false;
    };
    let second_line = &state.markdown[d_info.content_byte_range.clone()];
    if !is_gfm_table_candidate_line(first_line)
        || is_gfm_table_delimiter_row(first_line)
        || !is_gfm_table_delimiter_row(second_line)
        || split_gfm_table_cells(first_line).len() != split_gfm_table_cells(second_line).len()
    {
        return false;
    }

    let alignments = parse_delimiter_alignments(second_line);
    let mut rows = Vec::new();
    let mut body_idx = 0u32;
    let mut table_end_ln = seg_sl + 1;
    for ln in seg_sl..=seg_el {
        let Some(r_info) = state.line_index.line(ln) else {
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

    let Some(e_info) = state.line_index.line(table_end_ln) else {
        return false;
    };
    state.blocks.push(SyntaxBlock {
        start_line: seg_sl,
        end_line: table_end_ln,
        prefix_max_end_line: 0,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Table {
            is_tentative_single_row: false,
            alignments,
            rows,
        },
    });
    true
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
        let entry = super::cst_inlines::BlockLineMapEntry {
            line_number: row.line_number,
            content_start_byte: cell.content_bytes.start,
            content_end_byte: cell.content_bytes.end,
            partial_tab_spaces: 0,
        };
        run_inline_postpasses(state.markdown, state.line_index, &[entry], &mut cell_inls);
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
        if info.is_blank {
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

fn finalize_syntax_document(
    line_index: LineIndex,
    (mut blocks, mut inlines, mut whitespace_spans): (
        Vec<SyntaxBlock>,
        Vec<SyntaxInline>,
        Vec<SyntaxWhitespaceSpan>,
    ),
) -> MarkdownSyntaxDocument {
    blocks.sort_by(|a, b| {
        a.start_line
            .cmp(&b.start_line)
            .then_with(|| a.byte_range.start.cmp(&b.byte_range.start))
            .then_with(|| block_kind_sort_rank(&a.kind).cmp(&block_kind_sort_rank(&b.kind)))
    });
    compute_block_prefix_max(&mut blocks);

    inlines.sort_by(|a, b| {
        a.start_line
            .cmp(&b.start_line)
            .then_with(|| a.full_bytes.start.cmp(&b.full_bytes.start))
            .then_with(|| Reverse(a.full_bytes.end).cmp(&Reverse(b.full_bytes.end)))
    });
    compute_inline_prefix_max(&mut inlines);

    whitespace_spans.sort_by_key(|ws| (ws.line_number, ws.byte_range.start));

    let checkpoints = compute_checkpoints(&line_index, &blocks);
    MarkdownSyntaxDocument {
        line_index,
        checkpoints,
        blocks,
        inlines,
        whitespace_spans,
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
        let is_multi_leaf = matches!(
            block.kind,
            SyntaxBlockKind::FencedCode { .. }
                | SyntaxBlockKind::IndentedCode { .. }
                | SyntaxBlockKind::DisplayMath { .. }
                | SyntaxBlockKind::RawSvgBlock { .. }
                | SyntaxBlockKind::HtmlBlock { .. }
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
        if info.is_blank && !multi_leaf_mask[info.line_number as usize] {
            checkpoints.push(MarkdownCheckpoint {
                line_number: info.line_number,
                byte_offset: info.byte_range.start,
                utf16_offset: info.utf16_range.loc,
            });
        }
    }
    checkpoints
}

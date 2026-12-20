use std::ops::Range;

use super::line_index::{strip_line_containers, LineIndex};
use super::syntax::{
    DisplayMathLineRole, InnerAtxHeadingSpan, ListIndentSpec, SyntaxBlock, SyntaxBlockKind,
    SyntaxSubLine,
};

pub(crate) struct AtxLineParts {
    pub level: u8,
    pub prefix_bytes: Range<usize>,
    pub title_bytes: Range<usize>,
    pub closing_bytes: Option<Range<usize>>,
    pub title: String,
}

/// Parses an ATX heading slice (starting at `slice_abs_start`, e.g. line start or after `> `).
pub(crate) fn parse_atx_slice(slice: &str, slice_abs_start: usize) -> Option<AtxLineParts> {
    let leading = slice.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 {
        return None;
    }
    let bytes = slice.as_bytes();
    let mut hashes = 0usize;
    while leading + hashes < bytes.len() && bytes[leading + hashes] == b'#' {
        hashes += 1;
    }
    if !(1..=6).contains(&hashes) {
        return None;
    }
    let after_hashes = leading + hashes;
    if after_hashes == bytes.len() {
        let end = slice_abs_start + after_hashes;
        return Some(AtxLineParts {
            level: hashes as u8,
            prefix_bytes: slice_abs_start..end,
            title_bytes: end..end,
            closing_bytes: None,
            title: String::new(),
        });
    }
    let spaces = bytes[after_hashes..]
        .iter()
        .take_while(|&&b| b == b' ' || b == b'\t')
        .count();
    if spaces == 0 {
        return None;
    }
    let prefix_len = after_hashes + spaces;
    let remainder = &slice[prefix_len..];
    let trimmed_end = remainder.trim_end_matches([' ', '\t']);
    let r_bytes = trimmed_end.as_bytes();
    let end_hashes = r_bytes.iter().rev().take_while(|&&b| b == b'#').count();

    let (title_rel_end, closing_rel_start) = if end_hashes > 0 {
        let before_closing = r_bytes.len() - end_hashes;
        if before_closing == 0 {
            (0, Some(prefix_len))
        } else if matches!(r_bytes[before_closing - 1], b' ' | b'\t') {
            let mut ws_start = before_closing;
            while ws_start > 0 && matches!(r_bytes[ws_start - 1], b' ' | b'\t') {
                ws_start -= 1;
            }
            (ws_start, Some(prefix_len + ws_start))
        } else {
            (trimmed_end.len(), None)
        }
    } else {
        (trimmed_end.len(), None)
    };

    let title_end = prefix_len + title_rel_end;
    let title = slice[prefix_len..title_end].trim().to_string();
    let closing_bytes = closing_rel_start
        .filter(|&c| c > prefix_len && c < slice.len())
        .map(|c| (slice_abs_start + c)..(slice_abs_start + slice.len()));

    Some(AtxLineParts {
        level: hashes as u8,
        prefix_bytes: slice_abs_start..(slice_abs_start + prefix_len),
        title_bytes: (slice_abs_start + prefix_len)..(slice_abs_start + title_end),
        closing_bytes,
        title,
    })
}

pub(crate) fn is_closing_fence_after_containers(
    line_bytes: &[u8],
    bq_depth: u32,
    list_indents: &[u32],
    fence_char: u8,
    min_len: usize,
) -> bool {
    let stripped = strip_line_containers(line_bytes, bq_depth, list_indents);
    let rest = &line_bytes[stripped.content_start_byte..];
    let leading = rest.iter().take_while(|&&b| b == b' ').count();
    if leading + stripped.partial_tab_spaces > 3 {
        return false;
    }
    let after_ws = &rest[leading..];
    let count = after_ws.iter().take_while(|&&b| b == fence_char).count();
    count >= min_len && after_ws[count..].iter().all(|&b| b == b' ' || b == b'\t')
}

pub(crate) fn parse_blockquote_prefix(line: &str) -> Option<(u8, usize)> {
    let leading = line.bytes().take_while(|&b| b == b' ').count();
    if leading > 3 {
        return None;
    }
    let bytes = line.as_bytes();
    let mut i = leading;
    let mut nest = 0u8;
    while i < bytes.len() {
        if bytes[i] == b'>' {
            nest = nest.saturating_add(1);
            i += 1;
            if matches!(bytes.get(i), Some(b' ' | b'\t')) {
                i += 1;
            }
        } else if nest > 0 && matches!(bytes[i], b' ' | b'\t') {
            i += 1;
        } else {
            break;
        }
    }
    (nest > 0).then_some((nest, i))
}

pub(crate) fn build_blockquote_block(
    markdown: &str,
    line_index: &LineIndex,
    start_line: u32,
    end_line: u32,
    leaf_mask: &[bool],
) -> Option<SyntaxBlock> {
    let mut sub_lines = Vec::new();
    let mut max_nest = 0u8;
    let mut first_ln = None;
    let mut last_ln = start_line;

    for ln in start_line..=end_line {
        if leaf_mask.get(ln as usize).copied().unwrap_or(false) {
            continue;
        }
        let Some(info) = line_index.line(ln) else {
            continue;
        };
        if info.over_max_len {
            continue;
        }
        let line_str = &markdown[info.content_byte_range.clone()];
        let Some((nest, marker_len)) = parse_blockquote_prefix(line_str) else {
            continue;
        };
        first_ln.get_or_insert(ln);
        last_ln = ln;
        max_nest = max_nest.max(nest);
        let ls = info.content_byte_range.start;
        let body_start = ls + marker_len;
        let body_end = info.content_byte_range.end;
        let inner_slice = &line_str[marker_len..];
        let inner_atx = parse_atx_slice(inner_slice, body_start)
            .filter(|parts| parts.prefix_bytes.end < body_end)
            .map(|parts| InnerAtxHeadingSpan {
                level: parts.level,
                prefix_bytes: parts.prefix_bytes,
                title_bytes: parts.title_bytes,
                closing_bytes: parts.closing_bytes,
                title: parts.title,
            });
        sub_lines.push(SyntaxSubLine::BlockquoteLine {
            line_number: ln,
            nest_level: nest,
            marker_bytes: ls..body_start,
            body_bytes: body_start..body_end,
            inner_atx,
        });
    }

    let s_ln = first_ln?;
    let s_info = line_index.line(s_ln)?;
    let e_info = line_index.line(last_ln)?;
    Some(SyntaxBlock {
        start_line: s_ln,
        end_line: last_ln,
        prefix_max_end_line: 0,
        in_blockquote: false,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::Blockquote {
            nest_level: max_nest,
            lines: sub_lines,
        },
    })
}

pub(crate) struct ListItemConfig {
    pub is_ordered: bool,
    pub item_number: u32,
    pub delimiter: Option<char>,
    pub is_tight: bool,
    pub is_task: bool,
    pub is_checked: bool,
    pub bq_depth: u32,
    pub parent_list_indents: Vec<u32>,
}

pub(crate) struct ParsedListItemLine {
    pub total_item_indent_cols: u32,
    pub block: SyntaxBlock,
}

pub(crate) fn build_list_item_block(
    markdown: &str,
    line_index: &LineIndex,
    start_line: u32,
    end_line: u32,
    cfg: &ListItemConfig,
) -> Option<ParsedListItemLine> {
    let s_info = line_index.line(start_line)?;
    if s_info.over_max_len {
        return None;
    }
    let e_info = line_index.line(end_line)?;
    let raw_bytes = &markdown.as_bytes()[s_info.content_byte_range.clone()];
    let stripped = strip_line_containers(raw_bytes, cfg.bq_depth, &cfg.parent_list_indents);
    let base_abs = s_info.content_byte_range.start;
    let lead_start = stripped.content_start_byte;
    let marker_start = stripped.first_nonspace_byte;
    let rest = &raw_bytes[marker_start..];

    let marker_len = if cfg.is_ordered {
        let digits = rest.iter().take_while(|b| b.is_ascii_digit()).count();
        if digits > 0 && matches!(rest.get(digits), Some(b'.' | b')')) {
            digits + 1
        } else {
            return None;
        }
    } else if matches!(rest.first(), Some(b'-' | b'*' | b'+')) {
        1
    } else {
        return None;
    };

    let after_marker = marker_start + marker_len;
    let ws_after = raw_bytes[after_marker..]
        .iter()
        .take_while(|&&b| b == b' ' || b == b'\t')
        .count();
    let post_ws_end = after_marker + ws_after;

    let (effective_is_task, effective_is_checked, box_bytes, space_after_box_bytes, body_rel_start) =
        parse_task_checkbox_prefix(raw_bytes, base_abs, post_ws_end, cfg);

    let marker_offset_cols = stripped.remaining_indent_cols;
    let post_cols = compute_post_marker_padding_cols(raw_bytes, marker_start, marker_len);
    let item_indent_cols = marker_offset_cols + post_cols;
    let total_indent_cols: u32 = cfg.parent_list_indents.iter().sum::<u32>() + marker_offset_cols;
    let nest_level = (total_indent_cols / 2).min(u32::from(u8::MAX)) as u8;

    let mut all_indents = cfg.parent_list_indents.clone();
    all_indents.push(item_indent_cols);
    let mut continuation_lines = Vec::new();
    for ln in (start_line + 1)..=end_line {
        if let Some(l_info) = line_index.line(ln) {
            let lb = &markdown.as_bytes()[l_info.content_byte_range.clone()];
            let cont = strip_line_containers(lb, cfg.bq_depth, &all_indents);
            let ls = l_info.content_byte_range.start;
            continuation_lines.push(SyntaxSubLine::ListContinuationLine {
                line_number: ln,
                indent_cols: item_indent_cols,
                indent_bytes: ls..(ls + cont.content_start_byte),
                body_bytes: (ls + cont.content_start_byte)..l_info.content_byte_range.end,
            });
        }
    }

    let block = SyntaxBlock {
        start_line,
        end_line,
        prefix_max_end_line: 0,
        in_blockquote: cfg.bq_depth > 0,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::ListItem {
            is_ordered: cfg.is_ordered,
            item_number: cfg.item_number,
            delimiter: cfg.delimiter,
            is_tight: cfg.is_tight,
            is_task: effective_is_task,
            is_checked: effective_is_checked,
            nest_level,
            indent_cols: item_indent_cols,
            leading_ws_bytes: (base_abs + lead_start)..(base_abs + marker_start),
            marker_symbol_bytes: (base_abs + marker_start)..(base_abs + after_marker),
            post_marker_ws_bytes: (base_abs + after_marker)..(base_abs + post_ws_end),
            box_bytes,
            space_after_box_bytes,
            body_bytes: (base_abs + body_rel_start)..s_info.content_byte_range.end,
            continuation_lines,
        },
    };
    Some(ParsedListItemLine {
        total_item_indent_cols: item_indent_cols,
        block,
    })
}

type TaskPrefixParts = (
    bool,
    bool,
    Option<Range<usize>>,
    Option<Range<usize>>,
    usize,
);

fn parse_task_checkbox_prefix(
    raw_bytes: &[u8],
    base_abs: usize,
    post_ws_end: usize,
    cfg: &ListItemConfig,
) -> TaskPrefixParts {
    let has_box = raw_bytes.len() >= post_ws_end + 3
        && matches!(
            &raw_bytes[post_ws_end..post_ws_end + 3],
            b"[ ]" | b"[x]" | b"[X]"
        );
    let has_quoted_task = cfg.bq_depth > 0
        && has_box
        && matches!(raw_bytes.get(post_ws_end + 3), None | Some(b' ' | b'\t'));
    let is_task = cfg.is_task || has_quoted_task;
    let is_checked = if cfg.is_task {
        cfg.is_checked
    } else {
        has_quoted_task && matches!(raw_bytes[post_ws_end + 1], b'x' | b'X')
    };
    if is_task && has_box {
        let box_s = base_abs + post_ws_end;
        let box_e = box_s + 3;
        let sp_len = raw_bytes[post_ws_end + 3..]
            .iter()
            .take_while(|&&b| b == b' ' || b == b'\t')
            .count();
        (
            true,
            is_checked,
            Some(box_s..box_e),
            Some(box_e..(box_e + sp_len)),
            post_ws_end + 3 + sp_len,
        )
    } else {
        (false, false, None, None, post_ws_end)
    }
}

fn compute_post_marker_padding_cols(
    raw_bytes: &[u8],
    marker_start: usize,
    marker_len: usize,
) -> u32 {
    let mut col = 0u32;
    for &b in &raw_bytes[..marker_start + marker_len] {
        col += if b == b'\t' { 4 - (col % 4) } else { 1 };
    }
    let save_col = col;
    let mut idx = marker_start + marker_len;
    while idx < raw_bytes.len() && col - save_col <= 5 {
        match raw_bytes[idx] {
            b' ' => col += 1,
            b'\t' => col += 4 - (col % 4),
            _ => break,
        }
        idx += 1;
    }
    let spaces_cols = col - save_col;
    if !(1..=4).contains(&spaces_cols) || idx == raw_bytes.len() {
        (marker_len as u32) + 1
    } else {
        (marker_len as u32) + spaces_cols
    }
}

pub(crate) fn build_fenced_code_block(
    markdown: &str,
    line_index: &LineIndex,
    start_line: u32,
    end_line: u32,
    fence_meta: (u8, usize, usize, String),
    bq_depth: u32,
    list_indents: &[u32],
) -> Option<SyntaxBlock> {
    let (fence_char, fence_len, fence_offset, language) = fence_meta;
    let s_info = line_index.line(start_line)?;
    if s_info.over_max_len {
        return None;
    }
    let e_info = line_index.line(end_line)?;
    let has_closing_fence = end_line > start_line
        && !e_info.over_max_len
        && is_closing_fence_after_containers(
            &markdown.as_bytes()[e_info.content_byte_range.clone()],
            bq_depth,
            list_indents,
            fence_char,
            fence_len,
        );
    let body_end_line = if has_closing_fence {
        end_line - 1
    } else {
        end_line
    };

    let open_raw = &markdown.as_bytes()[s_info.content_byte_range.clone()];
    let open_leading_spaces = open_raw
        .iter()
        .take_while(|&&b| b == b' ')
        .count()
        .min(usize::from(u16::MAX)) as u16;

    let mut body_lines = Vec::new();
    let mut raw_body_slices = Vec::new();
    for ln in (start_line + 1)..=body_end_line {
        let Some(info) = line_index.line(ln) else {
            continue;
        };
        let lb = &markdown.as_bytes()[info.content_byte_range.clone()];
        let raw_leading = lb
            .iter()
            .take_while(|&&b| b == b' ')
            .count()
            .min(usize::from(u16::MAX)) as u16;
        let stripped = strip_line_containers(lb, bq_depth, list_indents);
        let rest = &lb[stripped.content_start_byte..];
        let drop_spaces = rest
            .iter()
            .take(fence_offset)
            .take_while(|&&b| b == b' ')
            .count();
        let code_start = info.content_byte_range.start + stripped.content_start_byte + drop_spaces;
        let code_end = info.content_byte_range.end;
        body_lines.push(SyntaxSubLine::CodeLine {
            line_number: ln,
            leading_spaces: raw_leading,
            stripped_prefix_bytes: info.content_byte_range.start..code_start,
            body_bytes: code_start..code_end,
        });
        raw_body_slices.push(&markdown[code_start..code_end]);
    }

    let enclosing_list = (!list_indents.is_empty()).then(|| {
        let cols: u32 = list_indents.iter().sum();
        ListIndentSpec {
            indent_cols: cols,
            nest_level: (cols / 2).min(u32::from(u8::MAX)) as u8,
            is_ordered: false,
            is_task: false,
        }
    });

    Some(SyntaxBlock {
        start_line,
        end_line,
        prefix_max_end_line: 0,
        in_blockquote: bq_depth > 0,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::FencedCode {
            has_closing_fence,
            language,
            fence_char,
            fence_len: fence_len.min(usize::from(u16::MAX)) as u16,
            fence_offset: open_leading_spaces,
            open_fence_bytes: s_info.content_byte_range.clone(),
            close_fence_bytes: has_closing_fence.then(|| e_info.content_byte_range.clone()),
            body_lines,
            body_source: raw_body_slices.join("\n"),
            enclosing_list,
        },
    })
}

pub(crate) fn build_indented_code_block(
    markdown: &str,
    line_index: &LineIndex,
    start_line: u32,
    mut end_line: u32,
    bq_depth: u32,
    list_indents: &[u32],
) -> Option<SyntaxBlock> {
    while end_line > start_line && line_index.line(end_line).is_some_and(|info| info.is_blank) {
        end_line -= 1;
    }
    let s_info = line_index.line(start_line)?;
    let e_info = line_index.line(end_line)?;
    let mut code_indent = list_indents.to_vec();
    code_indent.push(4);

    let mut lines = Vec::new();
    let mut slices = Vec::new();
    for ln in start_line..=end_line {
        let Some(info) = line_index.line(ln) else {
            continue;
        };
        let lb = &markdown.as_bytes()[info.content_byte_range.clone()];
        let stripped = strip_line_containers(lb, bq_depth, &code_indent);
        let ls = info.content_byte_range.start;
        let body_s = ls + stripped.content_start_byte;
        let body_e = info.content_byte_range.end;
        lines.push(SyntaxSubLine::IndentedCodeLine {
            line_number: ln,
            indent_bytes: ls..body_s,
            body_bytes: body_s..body_e,
        });
        slices.push(&markdown[body_s..body_e]);
    }

    Some(SyntaxBlock {
        start_line,
        end_line,
        prefix_max_end_line: 0,
        in_blockquote: bq_depth > 0,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::IndentedCode {
            lines,
            body_source: slices.join("\n"),
        },
    })
}

struct LeafScanEnv<'a> {
    markdown: &'a str,
    line_index: &'a LineIndex,
    code_or_html_mask: &'a [bool],
    total_lines: u32,
}

/// Scans Folio's block-level `$$...$$` display math and standalone `<svg>...</svg>` blocks
/// outside `code_or_html_mask`, marking claimed lines in `extension_leaf_mask`.
pub(crate) fn prescan_display_math_and_svg_blocks(
    markdown: &str,
    line_index: &LineIndex,
    code_or_html_mask: &[bool],
    extension_leaf_mask: &mut [bool],
    blocks: &mut Vec<SyntaxBlock>,
) {
    let env = LeafScanEnv {
        markdown,
        line_index,
        code_or_html_mask,
        total_lines: line_index.line_count() as u32,
    };
    let mut ln = 1u32;
    while ln <= env.total_lines {
        if env
            .code_or_html_mask
            .get(ln as usize)
            .copied()
            .unwrap_or(false)
        {
            ln += 1;
            continue;
        }
        let Some(info) = env.line_index.line(ln) else {
            ln += 1;
            continue;
        };
        if info.over_max_len {
            ln += 1;
            continue;
        }
        let trimmed = env.markdown[info.content_byte_range.clone()].trim();
        if trimmed
            .as_bytes()
            .get(..4)
            .is_some_and(|p| p.eq_ignore_ascii_case(b"<svg"))
        {
            if let Some(next_ln) = try_consume_svg_block(&env, ln, extension_leaf_mask, blocks) {
                ln = next_ln;
                continue;
            }
        }
        if let Some(after_open) = trimmed.strip_prefix("$$") {
            ln = consume_display_math_block(&env, ln, after_open, extension_leaf_mask, blocks);
            continue;
        }
        ln += 1;
    }
}

fn try_consume_svg_block(
    env: &LeafScanEnv<'_>,
    start_ln: u32,
    extension_leaf_mask: &mut [bool],
    blocks: &mut Vec<SyntaxBlock>,
) -> Option<u32> {
    let s_info = env.line_index.line(start_ln)?;
    let first_line = &env.markdown[s_info.content_byte_range.clone()];
    let first_trimmed = first_line.trim();
    let lower_first = first_trimmed.to_ascii_lowercase();
    if lower_first.contains("</svg>") || lower_first.ends_with("/>") {
        let norm = crate::mermaid::normalize_svg_markup(first_trimmed);
        let (normalized_svg, width, height) = match norm {
            Some((s, w, h)) => (Some(s), w, h),
            None => (None, 0.0, 0.0),
        };
        extension_leaf_mask[start_ln as usize] = true;
        blocks.push(SyntaxBlock {
            start_line: start_ln,
            end_line: start_ln,
            prefix_max_end_line: 0,
            in_blockquote: false,
            in_webview_html_block: false,
            byte_range: s_info.byte_range.clone(),
            content_byte_range: s_info.content_byte_range.clone(),
            kind: SyntaxBlockKind::RawSvgBlock {
                is_single_line: true,
                raw_svg_source: first_trimmed.to_string(),
                normalized_svg,
                width,
                height,
            },
        });
        return Some(start_ln + 1);
    }

    let mut cur = start_ln + 1;
    let mut raw_lines = vec![first_line];
    let mut closed_at = None;
    while cur <= env.total_lines
        && !env
            .code_or_html_mask
            .get(cur as usize)
            .copied()
            .unwrap_or(false)
    {
        if let Some(c_info) = env.line_index.line(cur) {
            let line_str = &env.markdown[c_info.content_byte_range.clone()];
            raw_lines.push(line_str);
            if line_str.to_ascii_lowercase().contains("</svg>") {
                closed_at = Some(cur);
                break;
            }
        }
        cur += 1;
    }

    let close_ln = closed_at?;
    for m in start_ln..=close_ln {
        extension_leaf_mask[m as usize] = true;
    }
    let raw_svg = raw_lines.join("\n");
    let raw_svg_source = raw_svg.trim().to_string();
    let norm = crate::mermaid::normalize_svg_markup(&raw_svg);
    let (normalized_svg, width, height) = match norm {
        Some((s, w, h)) => (Some(s), w, h),
        None => (None, 0.0, 0.0),
    };
    let e_info = env.line_index.line(close_ln)?;
    blocks.push(SyntaxBlock {
        start_line: start_ln,
        end_line: close_ln,
        prefix_max_end_line: 0,
        in_blockquote: false,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::RawSvgBlock {
            is_single_line: false,
            raw_svg_source,
            normalized_svg,
            width,
            height,
        },
    });
    Some(close_ln + 1)
}

fn consume_display_math_block(
    env: &LeafScanEnv<'_>,
    start_ln: u32,
    after_open: &str,
    extension_leaf_mask: &mut [bool],
    blocks: &mut Vec<SyntaxBlock>,
) -> u32 {
    let Some(s_info) = env.line_index.line(start_ln) else {
        return start_ln + 1;
    };
    if !after_open.is_empty() && after_open != "$$" && after_open.ends_with("$$") {
        let latex = after_open[..after_open.len() - 2].trim().to_string();
        extension_leaf_mask[start_ln as usize] = true;
        blocks.push(SyntaxBlock {
            start_line: start_ln,
            end_line: start_ln,
            prefix_max_end_line: 0,
            in_blockquote: false,
            in_webview_html_block: false,
            byte_range: s_info.byte_range.clone(),
            content_byte_range: s_info.content_byte_range.clone(),
            kind: SyntaxBlockKind::DisplayMath {
                has_closing_delimiter: true,
                is_single_line: true,
                open_delim_bytes: s_info.content_byte_range.clone(),
                close_delim_bytes: None,
                multiline_latex: latex.clone(),
                latex,
                lines: vec![SyntaxSubLine::DisplayMathLine {
                    line_number: start_ln,
                    role: DisplayMathLineRole::SingleLine,
                }],
            },
        });
        return start_ln + 1;
    }

    let mut math_lines = Vec::new();
    if !after_open.trim().is_empty() {
        math_lines.push(after_open.trim());
    }
    let mut sub_lines = vec![SyntaxSubLine::DisplayMathLine {
        line_number: start_ln,
        role: DisplayMathLineRole::OpenDelimiter,
    }];
    let mut cur = start_ln + 1;
    let mut closed_at = None;
    while cur <= env.total_lines
        && !env
            .code_or_html_mask
            .get(cur as usize)
            .copied()
            .unwrap_or(false)
    {
        if let Some(c_info) = env.line_index.line(cur) {
            let line_str = &env.markdown[c_info.content_byte_range.clone()];
            if line_str.trim().starts_with("$$") {
                sub_lines.push(SyntaxSubLine::DisplayMathLine {
                    line_number: cur,
                    role: DisplayMathLineRole::CloseDelimiter,
                });
                closed_at = Some(cur);
                break;
            }
            math_lines.push(line_str);
            sub_lines.push(SyntaxSubLine::DisplayMathLine {
                line_number: cur,
                role: DisplayMathLineRole::Body,
            });
        }
        cur += 1;
    }

    let end_ln = closed_at.unwrap_or(env.total_lines);
    for m in start_ln..=end_ln {
        extension_leaf_mask[m as usize] = true;
    }
    let e_info = env.line_index.line(end_ln).unwrap_or(s_info);
    let close_delim_bytes = closed_at
        .and_then(|cl| env.line_index.line(cl))
        .map(|ci| ci.content_byte_range.clone());
    blocks.push(SyntaxBlock {
        start_line: start_ln,
        end_line: end_ln,
        prefix_max_end_line: 0,
        in_blockquote: false,
        in_webview_html_block: false,
        byte_range: s_info.byte_range.start..e_info.byte_range.end,
        content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
        kind: SyntaxBlockKind::DisplayMath {
            has_closing_delimiter: closed_at.is_some(),
            is_single_line: false,
            open_delim_bytes: s_info.content_byte_range.clone(),
            close_delim_bytes,
            latex: math_lines.join(" ").trim().to_string(),
            multiline_latex: math_lines.join("\n").trim().to_string(),
            lines: sub_lines,
        },
    });
    end_ln + 1
}

/// Attempts to parse a single-line or 2-line CommonMark link reference definition
/// (`[label]: destination "title"`) starting at `start_ln` (`<= max_ln`).
pub(crate) fn try_parse_link_ref_def(
    markdown: &str,
    line_index: &LineIndex,
    start_ln: u32,
    max_ln: u32,
    bq_depth: u32,
    list_indents: &[u32],
) -> Option<(u32, SyntaxBlock)> {
    let s_info = line_index.line(start_ln)?;
    if s_info.over_max_len {
        return None;
    }
    let raw_b = &markdown.as_bytes()[s_info.content_byte_range.clone()];
    let stripped = strip_line_containers(raw_b, bq_depth, list_indents);
    let prefix_abs_start = s_info.content_byte_range.start + stripped.content_start_byte;
    let rest = &markdown[prefix_abs_start..s_info.content_byte_range.end];
    let lead_sp = rest.bytes().take_while(|&b| b == b' ').count();
    if lead_sp + stripped.partial_tab_spaces > 3 {
        return None;
    }
    let after_sp = &rest[lead_sp..];
    if !after_sp.starts_with('[') {
        return None;
    }
    let label_open_abs = prefix_abs_start + lead_sp;
    let close_rel = find_ref_label_close(&after_sp.as_bytes()[1..])?;
    let after_bracket = &after_sp[1 + close_rel + 1..];
    let rest_after_colon = after_bracket.strip_prefix(':')?;
    let label_str = &after_sp[1..1 + close_rel];
    if label_str.trim().is_empty() {
        return None;
    }
    let colon_abs_end = label_open_abs + 1 + close_rel + 2;
    let prefix_bytes = prefix_abs_start..colon_abs_end;
    let label_bytes = (label_open_abs + 1)..(label_open_abs + 1 + close_rel);

    let same_lead_ws = rest_after_colon.len() - rest_after_colon.trim_start().len();
    let trimmed_same_line = rest_after_colon[same_lead_ws..].trim_end();
    let (end_ln, dest_abs_base, dest_and_title) = if !trimmed_same_line.is_empty() {
        (start_ln, colon_abs_end + same_lead_ws, trimmed_same_line)
    } else if start_ln < max_ln {
        let next_info = line_index.line(start_ln + 1)?;
        if next_info.over_max_len {
            return None;
        }
        let next_b = &markdown.as_bytes()[next_info.content_byte_range.clone()];
        let next_stripped = strip_line_containers(next_b, bq_depth, list_indents);
        let next_base = next_info.content_byte_range.start + next_stripped.content_start_byte;
        let next_str = &markdown[next_base..next_info.content_byte_range.end];
        let n_ws = next_str.len() - next_str.trim_start().len();
        let t = next_str[n_ws..].trim_end();
        if t.is_empty() {
            return None;
        }
        (start_ln + 1, next_base + n_ws, t)
    } else {
        return None;
    };

    let parsed = parse_ref_dest_and_title(dest_and_title, dest_abs_base)?;
    let e_info = line_index.line(end_ln)?;
    Some((
        end_ln,
        SyntaxBlock {
            start_line: start_ln,
            end_line: end_ln,
            prefix_max_end_line: 0,
            in_blockquote: bq_depth > 0,
            in_webview_html_block: false,
            byte_range: s_info.byte_range.start..e_info.byte_range.end,
            content_byte_range: s_info.content_byte_range.start..e_info.content_byte_range.end,
            kind: SyntaxBlockKind::LinkRefDef {
                prefix_bytes,
                label_bytes,
                dest_bytes: parsed.dest_bytes,
                title_bytes: parsed.title_bytes,
                url: parsed.url,
                title: parsed.title,
            },
        },
    ))
}

fn find_ref_label_close(bytes: &[u8]) -> Option<usize> {
    let mut i = 0usize;
    while i < bytes.len() && i < 999 {
        match bytes[i] {
            b'\\' => i += 2,
            b'[' => return None,
            b']' => return Some(i),
            _ => i += 1,
        }
    }
    None
}

struct ParsedRefDestTitle {
    dest_bytes: Range<usize>,
    title_bytes: Option<Range<usize>>,
    url: String,
    title: Option<String>,
}

fn parse_ref_dest_and_title(raw: &str, raw_abs_start: usize) -> Option<ParsedRefDestTitle> {
    let (dest_raw_len, url, after_dest) = if let Some(after_lt) = raw.strip_prefix('<') {
        let gt = after_lt.find('>')?;
        if after_lt[..gt].contains('<') {
            return None;
        }
        let d_len = 1 + gt + 1;
        (d_len, after_lt[..gt].to_string(), &raw[d_len..])
    } else {
        let end = raw.find(char::is_whitespace).unwrap_or(raw.len());
        if end == 0 {
            return None;
        }
        (end, raw[..end].to_string(), &raw[end..])
    };
    let dest_bytes = raw_abs_start..(raw_abs_start + dest_raw_len);
    let ws_before_title = after_dest.len() - after_dest.trim_start().len();
    let rem = after_dest[ws_before_title..].trim_end();
    if rem.is_empty() {
        return Some(ParsedRefDestTitle {
            dest_bytes,
            title_bytes: None,
            url,
            title: None,
        });
    }
    if ws_before_title == 0 {
        return None;
    }
    let bytes = rem.as_bytes();
    let open_ch = bytes[0];
    let close_ch = match open_ch {
        b'"' => b'"',
        b'\'' => b'\'',
        b'(' => b')',
        _ => return None,
    };
    if rem.len() < 2 || bytes[rem.len() - 1] != close_ch {
        return None;
    }
    // Reject titles with unescaped closing delimiters (or unescaped '(' inside '(...)')
    // such as `[a]: /url "one" "two"`.
    let inner = &bytes[1..rem.len() - 1];
    let mut idx = 0usize;
    while idx < inner.len() {
        let b = inner[idx];
        if b == b'\\' {
            idx += 2;
            continue;
        }
        if b == close_ch || (open_ch == b'(' && b == b'(') {
            return None;
        }
        idx += 1;
    }
    let title_start = raw_abs_start + dest_raw_len + ws_before_title;
    Some(ParsedRefDestTitle {
        dest_bytes,
        title_bytes: Some(title_start..(title_start + rem.len())),
        url,
        title: Some(rem[1..rem.len() - 1].to_string()),
    })
}

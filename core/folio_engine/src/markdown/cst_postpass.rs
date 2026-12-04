use std::ops::Range;

use super::cst_inlines::BlockLineMapEntry;
use super::line_index::LineIndex;
use super::syntax::{SyntaxInline, SyntaxInlineKind, SyntaxWhitespaceKind, SyntaxWhitespaceSpan};
use super::tables::{inline_math_next_closers, try_match_dollar_span};
use super::types::HtmlInlineTagKind;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ProseLineKind {
    Paragraph,
    ListItem,
    Blockquote(u8),
    NonProse,
}

#[derive(Debug, Clone)]
pub(crate) struct ProseLineSlice {
    pub line_number: u32,
    pub kind: ProseLineKind,
    pub prose_bytes: Range<usize>,
    pub content_bytes: Range<usize>,
    pub line_bytes: Range<usize>,
    pub over_max_len: bool,
}

const fn is_ascii_punctuation_byte(b: u8) -> bool {
    matches!(
        b,
        b'!' | b'"'
            | b'#'
            | b'$'
            | b'%'
            | b'&'
            | b'\''
            | b'('
            | b')'
            | b'*'
            | b'+'
            | b','
            | b'-'
            | b'.'
            | b'/'
            | b':'
            | b';'
            | b'<'
            | b'='
            | b'>'
            | b'?'
            | b'@'
            | b'['
            | b'\\'
            | b']'
            | b'^'
            | b'_'
            | b'`'
            | b'{'
            | b'|'
            | b'}'
            | b'~'
    )
}

fn ranges_overlap(a: &Range<usize>, b: &Range<usize>) -> bool {
    a.start < b.end && b.start < a.end
}

fn normalize_ranges(mut ranges: Vec<Range<usize>>) -> Vec<Range<usize>> {
    ranges.retain(|r| r.start < r.end);
    ranges.sort_unstable_by(|a, b| a.start.cmp(&b.start).then_with(|| a.end.cmp(&b.end)));
    let mut merged: Vec<Range<usize>> = Vec::with_capacity(ranges.len());
    for range in ranges {
        if let Some(last) = merged.last_mut() {
            if range.start <= last.end {
                last.end = last.end.max(range.end);
                continue;
            }
        }
        merged.push(range);
    }
    merged
}

fn overlaps_sorted_ranges(sorted_disjoint: &[Range<usize>], target: &Range<usize>) -> bool {
    let idx = sorted_disjoint.partition_point(|r| r.end <= target.start);
    sorted_disjoint
        .get(idx)
        .is_some_and(|r| ranges_overlap(r, target))
}

pub(crate) fn run_inline_postpasses(
    markdown: &str,
    line_index: &LineIndex,
    entries: &[BlockLineMapEntry],
    block_inlines: &mut Vec<SyntaxInline>,
) {
    let math_exclusions = build_math_exclusion_ranges(block_inlines);
    let mut math_spans = Vec::new();
    for entry in entries {
        if entry.over_max_len || entry.content_end_byte <= entry.content_start_byte {
            continue;
        }
        scan_line_inline_math(
            markdown,
            line_index,
            entry,
            &math_exclusions,
            &mut math_spans,
        );
    }

    if !math_spans.is_empty() {
        let math_ranges =
            normalize_ranges(math_spans.iter().map(|m| m.full_bytes.clone()).collect());
        block_inlines.retain(|inl| !overlaps_sorted_ranges(&math_ranges, &inl.full_bytes));
        block_inlines.extend(math_spans);
    }

    let post_exclusions = build_post_math_exclusion_ranges(block_inlines);
    let mut extra_inlines = Vec::new();
    for entry in entries {
        if entry.over_max_len || entry.content_end_byte <= entry.content_start_byte {
            continue;
        }
        scan_line_highlights_and_escapes(
            markdown,
            line_index,
            entry,
            &post_exclusions,
            &mut extra_inlines,
        );
    }
    block_inlines.extend(extra_inlines);
    block_inlines.sort_by(|a, b| {
        a.full_bytes
            .start
            .cmp(&b.full_bytes.start)
            .then_with(|| b.full_bytes.end.cmp(&a.full_bytes.end))
    });
}

fn build_math_exclusion_ranges(inlines: &[SyntaxInline]) -> Vec<Range<usize>> {
    let mut ranges = Vec::new();
    for inl in inlines {
        match &inl.kind {
            SyntaxInlineKind::Code { .. }
            | SyntaxInlineKind::AngleAutolink { .. }
            | SyntaxInlineKind::HtmlBr
            | SyntaxInlineKind::HtmlSvg { .. }
            | SyntaxInlineKind::HtmlMedia { .. }
            | SyntaxInlineKind::HtmlStandaloneFold { .. } => ranges.push(inl.full_bytes.clone()),
            SyntaxInlineKind::HtmlPaired {
                tag: HtmlInlineTagKind::Code,
            } => ranges.push(inl.full_bytes.clone()),
            SyntaxInlineKind::HtmlPaired { .. } => {
                ranges.push(inl.open_bytes.clone());
                ranges.push(inl.close_bytes.clone());
            }
            SyntaxInlineKind::Link {
                is_reference: false,
                ..
            }
            | SyntaxInlineKind::Image {
                is_reference: false,
                ..
            }
            | SyntaxInlineKind::AnchorImage { .. } => {
                ranges.push(inl.open_bytes.clone());
                ranges.push(inl.close_bytes.clone());
            }
            _ => {}
        }
    }
    normalize_ranges(ranges)
}

fn build_post_math_exclusion_ranges(inlines: &[SyntaxInline]) -> Vec<Range<usize>> {
    let mut ranges = build_math_exclusion_ranges(inlines);
    for inl in inlines {
        match &inl.kind {
            SyntaxInlineKind::Math { .. } | SyntaxInlineKind::BareAutolink { .. } => {
                ranges.push(inl.full_bytes.clone());
            }
            SyntaxInlineKind::Link {
                is_reference: true, ..
            }
            | SyntaxInlineKind::Image {
                is_reference: true, ..
            } => {
                ranges.push(inl.open_bytes.clone());
                ranges.push(inl.close_bytes.clone());
            }
            SyntaxInlineKind::Emphasis
            | SyntaxInlineKind::Strong
            | SyntaxInlineKind::StrongEmphasis
            | SyntaxInlineKind::Strikethrough => {
                ranges.push(inl.open_bytes.clone());
                ranges.push(inl.close_bytes.clone());
            }
            _ => {}
        }
    }
    normalize_ranges(ranges)
}

fn mask_line_exclusions(
    line_bytes: &[u8],
    line_start: usize,
    line_end: usize,
    exclusions: &[Range<usize>],
) -> Vec<u8> {
    let mut buf = line_bytes.to_vec();
    let start_idx = exclusions.partition_point(|ex| ex.end <= line_start);
    for ex in &exclusions[start_idx..] {
        if ex.start >= line_end {
            break;
        }
        let s = ex.start.max(line_start) - line_start;
        let e = ex.end.min(line_end) - line_start;
        buf[s..e].fill(b'x');
    }
    buf
}

fn scan_line_inline_math(
    markdown: &str,
    line_index: &LineIndex,
    entry: &BlockLineMapEntry,
    exclusions: &[Range<usize>],
    out: &mut Vec<SyntaxInline>,
) {
    let raw = &markdown.as_bytes()[entry.content_start_byte..entry.content_end_byte];
    if !raw.contains(&b'$') {
        return;
    }
    let masked = mask_line_exclusions(
        raw,
        entry.content_start_byte,
        entry.content_end_byte,
        exclusions,
    );
    if !masked.contains(&b'$') {
        return;
    }
    let closers = inline_math_next_closers(&masked);
    let mut i = 0usize;
    while i < masked.len() {
        if masked[i] == b'\\' {
            i += 2;
            continue;
        }
        if let Some(end) = try_match_dollar_span(&masked, i, &closers) {
            let abs_start = entry.content_start_byte + i;
            let abs_end = entry.content_start_byte + end;
            out.push(SyntaxInline::new(
                line_index,
                abs_start..abs_end,
                abs_start..(abs_start + 1),
                (abs_start + 1)..(abs_end - 1),
                (abs_end - 1)..abs_end,
                SyntaxInlineKind::Math {
                    latex: markdown[(abs_start + 1)..(abs_end - 1)].to_string(),
                },
            ));
            i = end;
            continue;
        }
        i += 1;
    }
}

fn scan_line_highlights_and_escapes(
    markdown: &str,
    line_index: &LineIndex,
    entry: &BlockLineMapEntry,
    exclusions: &[Range<usize>],
    out: &mut Vec<SyntaxInline>,
) {
    let raw = &markdown.as_bytes()[entry.content_start_byte..entry.content_end_byte];
    if !raw.contains(&b'=') && !raw.contains(&b'\\') {
        return;
    }
    let masked = mask_line_exclusions(
        raw,
        entry.content_start_byte,
        entry.content_end_byte,
        exclusions,
    );
    let mut i = 0usize;
    let mut highlight_exhausted_from = usize::MAX;

    while i < masked.len() {
        if masked[i] == b'\\' && i + 1 < masked.len() && is_ascii_punctuation_byte(raw[i + 1]) {
            let abs_s = entry.content_start_byte + i;
            out.push(SyntaxInline::new(
                line_index,
                abs_s..(abs_s + 2),
                abs_s..(abs_s + 1),
                (abs_s + 1)..(abs_s + 2),
                (abs_s + 2)..(abs_s + 2),
                SyntaxInlineKind::Escape {
                    escaped_char: raw[i + 1] as char,
                },
            ));
            i += 2;
            continue;
        }

        if i + 3 < masked.len()
            && i < highlight_exhausted_from
            && masked[i] == b'='
            && masked[i + 1] == b'='
            && masked[i + 2] != b'='
            && !masked[i + 2].is_ascii_whitespace()
            && (i == 0 || raw[i - 1] != b'=')
        {
            match find_highlight_close(&masked, raw, i + 2) {
                HighlightClose::Found(close_rel) => {
                    let close_idx = i + 2 + close_rel;
                    let abs_s = entry.content_start_byte + i;
                    let abs_c = entry.content_start_byte + close_idx;
                    out.push(SyntaxInline::new(
                        line_index,
                        abs_s..(abs_c + 2),
                        abs_s..(abs_s + 2),
                        (abs_s + 2)..abs_c,
                        abs_c..(abs_c + 2),
                        SyntaxInlineKind::Highlight,
                    ));
                    i += 2;
                    continue;
                }
                HighlightClose::Blocked => {}
                HighlightClose::Exhausted => {
                    highlight_exhausted_from = highlight_exhausted_from.min(i);
                }
            }
        }
        i += 1;
    }
}

enum HighlightClose {
    Found(usize),
    Blocked,
    Exhausted,
}

fn find_highlight_close(masked: &[u8], raw: &[u8], from: usize) -> HighlightClose {
    let mut j = from;
    while j + 2 <= masked.len() {
        if masked[j] == b'\\' {
            j += 2;
            continue;
        }
        if masked[j] == b'=' && masked[j + 1] == b'=' {
            if raw.get(j + 2) == Some(&b'=') {
                while j < masked.len() && raw[j] == b'=' {
                    j += 1;
                }
                continue;
            }
            if j == from || masked[j - 1].is_ascii_whitespace() {
                if j > from && j + 2 < masked.len() && !masked[j + 2].is_ascii_whitespace() {
                    return HighlightClose::Blocked;
                }
                j += 2;
                continue;
            }
            return HighlightClose::Found(j - from);
        }
        j += 1;
    }
    HighlightClose::Exhausted
}

pub(crate) fn build_whitespace_exclusions(inlines: &[SyntaxInline]) -> Vec<Range<usize>> {
    normalize_ranges(
        inlines
            .iter()
            .filter_map(|inl| match &inl.kind {
                SyntaxInlineKind::Code { .. }
                | SyntaxInlineKind::Math { .. }
                | SyntaxInlineKind::HtmlBr
                | SyntaxInlineKind::HtmlSvg { .. }
                | SyntaxInlineKind::HtmlMedia { .. }
                | SyntaxInlineKind::HtmlStandaloneFold { .. } => Some(inl.full_bytes.clone()),
                SyntaxInlineKind::HtmlPaired {
                    tag: HtmlInlineTagKind::Code,
                } => Some(inl.full_bytes.clone()),
                _ => None,
            })
            .collect(),
    )
}

const fn can_join_prose_lines(curr: ProseLineKind, next: ProseLineKind) -> bool {
    match (curr, next) {
        (ProseLineKind::Paragraph | ProseLineKind::ListItem, ProseLineKind::Paragraph) => true,
        (ProseLineKind::Blockquote(a), ProseLineKind::Blockquote(b)) => a == b,
        _ => false,
    }
}

fn ends_with_hard_line_break(line_text: &str) -> bool {
    if line_text.ends_with("  ") {
        return true;
    }
    let trailing_bs = line_text.bytes().rev().take_while(|&b| b == b'\\').count();
    if trailing_bs % 2 == 1 {
        return true;
    }
    let lower = line_text.trim().to_ascii_lowercase();
    lower.ends_with("<br>") || lower.ends_with("<br/>") || lower.ends_with("<br />")
}

/// Collects soft/hard line breaks, joined-run edge spaces, and inactive prose whitespace
/// collapse spans across a paragraph's lines.
pub(crate) fn collect_paragraph_whitespace(
    markdown: &str,
    slices: &[ProseLineSlice],
    block_inlines: &[SyntaxInline],
    in_webview_html_block: bool,
    out: &mut Vec<SyntaxWhitespaceSpan>,
) {
    if slices.is_empty() {
        return;
    }
    let exclusions = build_whitespace_exclusions(block_inlines);
    let bytes = markdown.as_bytes();
    let mut joins_next = vec![false; slices.len()];

    for i in 0..slices.len().saturating_sub(1) {
        let cur = &slices[i];
        let nxt = &slices[i + 1];
        if cur.over_max_len || nxt.over_max_len || nxt.line_number != cur.line_number + 1 {
            continue;
        }
        let has_lf = cur.line_bytes.end > cur.content_bytes.end
            && bytes.get(cur.line_bytes.end - 1) == Some(&b'\n');
        if !has_lf {
            continue;
        }
        let line_text = &markdown[cur.content_bytes.clone()];
        if can_join_prose_lines(cur.kind, nxt.kind) && !ends_with_hard_line_break(line_text) {
            joins_next[i] = true;
            out.push(SyntaxWhitespaceSpan {
                line_number: cur.line_number,
                in_webview_html_block,
                byte_range: (cur.line_bytes.end - 1)..cur.line_bytes.end,
                kind: SyntaxWhitespaceKind::SoftLineBreak,
            });
        } else if line_text.ends_with("  ") {
            out.push(SyntaxWhitespaceSpan {
                line_number: cur.line_number,
                in_webview_html_block,
                byte_range: cur.content_bytes.end..cur.line_bytes.end,
                kind: SyntaxWhitespaceKind::HardLineBreak,
            });
        }
    }

    for (idx, slice) in slices.iter().enumerate() {
        if slice.over_max_len || slice.prose_bytes.end <= slice.prose_bytes.start {
            continue;
        }
        let joined_from_prev = idx > 0 && joins_next[idx - 1];
        let joined_to_next = joins_next[idx];
        collect_range_space_runs(
            bytes,
            slice.line_number,
            slice.prose_bytes.clone(),
            (joined_from_prev, joined_to_next, in_webview_html_block),
            &exclusions,
            out,
        );
    }
}

pub(crate) fn collect_single_range_inactive_whitespace(
    markdown: &str,
    line_number: u32,
    range: Range<usize>,
    inlines: &[SyntaxInline],
    in_webview_html_block: bool,
    out: &mut Vec<SyntaxWhitespaceSpan>,
) {
    if range.end <= range.start {
        return;
    }
    let exclusions = build_whitespace_exclusions(inlines);
    collect_range_space_runs(
        markdown.as_bytes(),
        line_number,
        range,
        (false, false, in_webview_html_block),
        &exclusions,
        out,
    );
}

fn collect_range_space_runs(
    bytes: &[u8],
    line_number: u32,
    range: Range<usize>,
    flags: (bool, bool, bool),
    exclusions: &[Range<usize>],
    out: &mut Vec<SyntaxWhitespaceSpan>,
) {
    let (joined_from_prev, joined_to_next, in_webview_html_block) = flags;
    let (s, e) = (range.start, range.end);
    let mut ex_idx = exclusions.partition_point(|ex| ex.end <= s);
    let mut i = s;
    while i < e {
        if !matches!(bytes[i], b' ' | b'\t') {
            i += 1;
            continue;
        }
        let run_start = i;
        while i < e && matches!(bytes[i], b' ' | b'\t') {
            i += 1;
        }
        let run = run_start..i;
        while ex_idx < exclusions.len() && exclusions[ex_idx].end <= run.start {
            ex_idx += 1;
        }
        if exclusions
            .get(ex_idx)
            .is_some_and(|ex| ranges_overlap(&run, ex))
        {
            continue;
        }
        if (run_start == s && joined_from_prev) || (i == e && joined_to_next) {
            out.push(SyntaxWhitespaceSpan {
                line_number,
                in_webview_html_block,
                byte_range: run,
                kind: SyntaxWhitespaceKind::JoinedContinuationEdge,
            });
        } else if run_start == s || i == e {
            out.push(SyntaxWhitespaceSpan {
                line_number,
                in_webview_html_block,
                byte_range: run,
                kind: SyntaxWhitespaceKind::InactiveProseCollapse,
            });
        } else if i - run_start >= 2 {
            out.push(SyntaxWhitespaceSpan {
                line_number,
                in_webview_html_block,
                byte_range: (run_start + 1)..i,
                kind: SyntaxWhitespaceKind::InactiveProseCollapse,
            });
        }
    }
}

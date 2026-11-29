use std::ops::Range;

use super::cst_inlines::BlockLineMapEntry;
use super::line_index::LineIndex;
use super::syntax::{SyntaxInline, SyntaxInlineKind, SyntaxWhitespaceKind, SyntaxWhitespaceSpan};
use super::tables::{inline_math_next_closers, try_match_dollar_span};
use super::types::HtmlInlineTagKind;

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

/// Runs Folio's inline post-passes (`$...$` Pandoc inline math, `==...==` highlight, and `\`
/// ASCII punctuation escapes) on an inline-bearing block or table cell, enforcing exact precedence:
/// - `Code`, `HtmlCode`, `AngleAutolink`, HTML tags, and explicit inline `(url)` link/image tails
///   protect against `$...$`, `==...==`, and `\` escapes.
/// - Valid `$...$` spans suppress any overlapping `cmark` `Link`, `Image`, `BareAutolink`,
///   `Emphasis`, `Strong`, `StrongEmphasis`, `Strikethrough`, or `Html*` spans.
pub(crate) fn run_inline_postpasses(
    markdown: &str,
    line_index: &LineIndex,
    entries: &[BlockLineMapEntry],
    block_inlines: &mut Vec<SyntaxInline>,
) {
    let math_exclusions = build_math_exclusion_ranges(block_inlines);
    let mut math_spans = Vec::new();
    for entry in entries {
        if entry.content_end_byte <= entry.content_start_byte {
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
        block_inlines.retain(|inl| {
            !math_spans
                .iter()
                .any(|m| ranges_overlap(&inl.full_bytes, &m.full_bytes))
        });
        block_inlines.extend(math_spans);
    }

    let post_exclusions = build_post_math_exclusion_ranges(block_inlines);
    let mut extra_inlines = Vec::new();
    for entry in entries {
        if entry.content_end_byte <= entry.content_start_byte {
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
    ranges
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
    ranges
}

fn mask_line_exclusions(
    line_bytes: &[u8],
    line_start: usize,
    line_end: usize,
    exclusions: &[Range<usize>],
) -> Vec<u8> {
    let mut buf = line_bytes.to_vec();
    let line_range = line_start..line_end;
    for ex in exclusions {
        if ranges_overlap(&line_range, ex) {
            let s = ex.start.max(line_start) - line_start;
            let e = ex.end.min(line_end) - line_start;
            buf[s..e].fill(b'x');
        }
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
            let ln = line_index.line_for_byte(abs_start);
            out.push(SyntaxInline {
                start_line: ln,
                end_line: ln,
                prefix_max_end_line: 0,
                full_bytes: abs_start..abs_end,
                open_bytes: abs_start..(abs_start + 1),
                inner_bytes: (abs_start + 1)..(abs_end - 1),
                close_bytes: (abs_end - 1)..abs_end,
                kind: SyntaxInlineKind::Math {
                    latex: markdown[(abs_start + 1)..(abs_end - 1)].to_string(),
                },
            });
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
            let ln = line_index.line_for_byte(abs_s);
            out.push(SyntaxInline {
                start_line: ln,
                end_line: ln,
                prefix_max_end_line: 0,
                full_bytes: abs_s..(abs_s + 2),
                open_bytes: abs_s..(abs_s + 1),
                inner_bytes: (abs_s + 1)..(abs_s + 2),
                close_bytes: (abs_s + 2)..(abs_s + 2),
                kind: SyntaxInlineKind::Escape {
                    escaped_char: raw[i + 1] as char,
                },
            });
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
                    let ln = line_index.line_for_byte(abs_s);
                    out.push(SyntaxInline {
                        start_line: ln,
                        end_line: ln,
                        prefix_max_end_line: 0,
                        full_bytes: abs_s..(abs_c + 2),
                        open_bytes: abs_s..(abs_s + 2),
                        inner_bytes: (abs_s + 2)..abs_c,
                        close_bytes: abs_c..(abs_c + 2),
                        kind: SyntaxInlineKind::Highlight,
                    });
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

/// Collects soft/hard line breaks, joined continuation edge whitespace, and multi-space prose
/// collapse spans on a `Paragraph`'s lines outside code, math, and HTML spans.
pub(crate) fn collect_paragraph_whitespace(
    markdown: &str,
    line_index: &LineIndex,
    entries: &[BlockLineMapEntry],
    block_inlines: &[SyntaxInline],
    out: &mut Vec<SyntaxWhitespaceSpan>,
) {
    let exclusions: Vec<Range<usize>> = block_inlines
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
            SyntaxInlineKind::HtmlPaired { .. } => None,
            _ => None,
        })
        .collect();

    for (idx, entry) in entries.iter().enumerate() {
        let Some(info) = line_index.line(entry.line_number) else {
            continue;
        };
        let s = entry.content_start_byte;
        let e = entry.content_end_byte;
        if e > s {
            collect_line_space_runs(
                markdown.as_bytes(),
                entry.line_number,
                s,
                e,
                idx > 0,
                &exclusions,
                out,
            );
        }
        if idx + 1 < entries.len() && info.byte_range.end > info.content_byte_range.end {
            let trailing_spaces = markdown.as_bytes()[s..e]
                .iter()
                .rev()
                .take_while(|&&b| b == b' ')
                .count();
            let kind = if trailing_spaces >= 2 {
                SyntaxWhitespaceKind::HardLineBreak
            } else {
                SyntaxWhitespaceKind::SoftLineBreak
            };
            out.push(SyntaxWhitespaceSpan {
                line_number: entry.line_number,
                byte_range: info.content_byte_range.end..info.byte_range.end,
                kind,
            });
        }
    }
}

fn collect_line_space_runs(
    bytes: &[u8],
    line_number: u32,
    s: usize,
    e: usize,
    is_continuation: bool,
    exclusions: &[Range<usize>],
    out: &mut Vec<SyntaxWhitespaceSpan>,
) {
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
        if exclusions.iter().any(|ex| ranges_overlap(&run, ex)) {
            continue;
        }
        if run_start == s && is_continuation {
            out.push(SyntaxWhitespaceSpan {
                line_number,
                byte_range: run,
                kind: SyntaxWhitespaceKind::JoinedContinuationEdge,
            });
        } else if run_start == s || i == e {
            out.push(SyntaxWhitespaceSpan {
                line_number,
                byte_range: run,
                kind: SyntaxWhitespaceKind::InactiveProseCollapse,
            });
        } else if i - run_start >= 2 {
            out.push(SyntaxWhitespaceSpan {
                line_number,
                byte_range: (run_start + 1)..i,
                kind: SyntaxWhitespaceKind::InactiveProseCollapse,
            });
        }
    }
}

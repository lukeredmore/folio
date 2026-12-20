use super::cst_parser::parse_markdown_syntax;
use super::line_index::LineIndex;
use super::syntax::{
    MarkdownSyntaxDocument, SyntaxBlock, SyntaxBlockKind, SyntaxInline, SyntaxInlineKind,
    SyntaxSubLine,
};
use super::types::{
    HtmlInlineTagKind, MarkdownAnalysis, MarkdownBlockDecoration, MarkdownBlockDecorationKind,
    OutlineHeadingItem, SyntaxFoldSpan, SyntaxTokenKind, TaskCheckboxSpan,
};

struct ProjectionCtx<'a> {
    text: &'a str,
    doc: &'a MarkdownSyntaxDocument,
    raw_line_active: Vec<bool>,
    line_active: Vec<bool>,
    focus_mode: bool,
    is_dark: bool,
    render_diagrams: bool,
}

impl<'a> ProjectionCtx<'a> {
    fn new(
        text: &'a str,
        doc: &'a MarkdownSyntaxDocument,
        cursor_byte_offset: usize,
        focus_mode: bool,
        pretty_mode: bool,
        is_dark: bool,
    ) -> Self {
        let count = doc.line_index.line_count();
        let mut raw_line_active = vec![false; count + 2];
        let mut line_active = vec![false; count + 2];

        for info in doc.line_index.lines() {
            let raw = cursor_byte_offset >= info.byte_range.start
                && cursor_byte_offset <= info.content_byte_range.end;
            raw_line_active[info.line_number as usize] = raw;
            line_active[info.line_number as usize] = raw || !pretty_mode;
        }

        for block in &doc.blocks {
            if matches!(block.kind, SyntaxBlockKind::SetextHeading { .. })
                && (block.start_line..=block.end_line)
                    .any(|ln| line_active.get(ln as usize).copied().unwrap_or(false))
            {
                for ln in block.start_line..=block.end_line {
                    if let Some(slot) = line_active.get_mut(ln as usize) {
                        *slot = true;
                    }
                }
            }
        }

        Self {
            text,
            doc,
            raw_line_active,
            line_active,
            focus_mode,
            is_dark,
            render_diagrams: true,
        }
    }

    fn span_active(&self, start_line: u32, end_line: u32) -> bool {
        (start_line..=end_line)
            .any(|ln| self.line_active.get(ln as usize).copied().unwrap_or(false))
    }

    fn raw_span_active(&self, start_line: u32, end_line: u32) -> bool {
        (start_line..=end_line).any(|ln| {
            self.raw_line_active
                .get(ln as usize)
                .copied()
                .unwrap_or(false)
        })
    }

    fn dim_factor(&self, raw_active: bool) -> f64 {
        if self.focus_mode && !raw_active {
            0.30
        } else {
            1.0
        }
    }

    fn line_index(&self) -> &LineIndex {
        &self.doc.line_index
    }
}

pub fn analyze_markdown_document(
    text: &str,
    cursor_byte_offset: usize,
    source_code_mode: bool,
    focus_mode: bool,
) -> MarkdownAnalysis {
    analyze_markdown_document_with_options(
        text,
        cursor_byte_offset,
        source_code_mode,
        focus_mode,
        true,
        true,
    )
}

pub fn analyze_markdown_document_with_options(
    text: &str,
    cursor_byte_offset: usize,
    source_code_mode: bool,
    focus_mode: bool,
    pretty_mode: bool,
    is_dark: bool,
) -> MarkdownAnalysis {
    analyze_markdown_document_impl(
        text,
        cursor_byte_offset,
        source_code_mode,
        focus_mode,
        pretty_mode,
        is_dark,
        true,
    )
}

pub fn analyze_markdown_document_for_decorations(
    text: &str,
    cursor_byte_offset: usize,
    pretty_mode: bool,
    is_dark: bool,
) -> MarkdownAnalysis {
    analyze_markdown_document_impl(
        text,
        cursor_byte_offset,
        false,
        false,
        pretty_mode,
        is_dark,
        false,
    )
}

fn analyze_markdown_document_impl(
    text: &str,
    cursor_byte_offset: usize,
    source_code_mode: bool,
    focus_mode: bool,
    pretty_mode: bool,
    is_dark: bool,
    render_diagrams: bool,
) -> MarkdownAnalysis {
    if text.is_empty() {
        return MarkdownAnalysis::default();
    }

    let doc = parse_markdown_syntax(text, source_code_mode, 0);
    let mut out = MarkdownAnalysis::default();

    if source_code_mode {
        for block in &doc.blocks {
            match &block.kind {
                SyntaxBlockKind::AtxHeading { level, title, .. }
                | SyntaxBlockKind::SetextHeading { level, title, .. } => {
                    out.headings.push(OutlineHeadingItem {
                        level: usize::from(*level),
                        title: title.clone(),
                        byte_offset: block.byte_range.start,
                        line_number: block.start_line as usize,
                    });
                }
                _ => {}
            }
        }
        return out;
    }

    let mut ctx = ProjectionCtx::new(
        text,
        &doc,
        cursor_byte_offset,
        focus_mode,
        pretty_mode,
        is_dark,
    );
    ctx.render_diagrams = render_diagrams;

    for block in &doc.blocks {
        if !block.in_webview_html_block {
            project_block(block, &ctx, &mut out);
        }
    }
    for inline in &doc.inlines {
        if !inline.in_webview_html_block {
            project_inline(inline, &ctx, &mut out);
        }
    }

    finalize_analysis(text, &mut out);
    out
}

fn project_block(block: &SyntaxBlock, ctx: &ProjectionCtx<'_>, out: &mut MarkdownAnalysis) {
    match &block.kind {
        SyntaxBlockKind::AtxHeading { .. } | SyntaxBlockKind::SetextHeading { .. } => {
            project_heading_block(block, ctx, out);
        }
        SyntaxBlockKind::FencedCode { .. } => project_fenced_code_block(block, ctx, out),
        SyntaxBlockKind::DisplayMath { .. } => project_display_math_block(block, ctx, out),
        SyntaxBlockKind::RawSvgBlock {
            normalized_svg: Some(normalized_svg),
            width,
            height,
            ..
        } => {
            let active = ctx.span_active(block.start_line, block.end_line);
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: block.content_byte_range.clone(),
                kind: SyntaxTokenKind::HtmlTag,
                is_revealed: active,
            });
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: block.byte_range.clone(),
                line_number: block.start_line as usize,
                kind: MarkdownBlockDecorationKind::SvgBlock {
                    svg: normalized_svg.clone(),
                    width: *width,
                    height: *height,
                    is_active: active,
                },
            });
        }
        SyntaxBlockKind::ThematicBreak => {
            let active = ctx.span_active(block.start_line, block.end_line);
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: block.content_byte_range.clone(),
                kind: SyntaxTokenKind::HorizontalRule,
                is_revealed: active,
            });
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: block.byte_range.clone(),
                line_number: block.start_line as usize,
                kind: MarkdownBlockDecorationKind::HorizontalRule,
            });
        }
        SyntaxBlockKind::Blockquote { lines, .. } => project_blockquote_lines(lines, ctx, out),
        SyntaxBlockKind::ListItem {
            is_task: true,
            is_checked,
            box_bytes: Some(box_range),
            ..
        } => {
            let active = ctx.span_active(block.start_line, block.start_line);
            out.task_checkboxes.push(TaskCheckboxSpan {
                byte_range: box_range.clone(),
                line_number: block.start_line as usize,
                is_checked: *is_checked,
                is_active: active,
            });
        }
        SyntaxBlockKind::Table { rows, .. } => {
            for row in rows {
                out.block_decorations.push(MarkdownBlockDecoration {
                    byte_range: row.line_bytes.clone(),
                    line_number: row.line_number as usize,
                    kind: MarkdownBlockDecorationKind::TableRow {
                        is_header: row.is_header,
                        is_separator: row.is_separator,
                        columns: row.column_texts(),
                    },
                });
            }
        }
        _ => {}
    }
}

fn project_heading_block(block: &SyntaxBlock, ctx: &ProjectionCtx<'_>, out: &mut MarkdownAnalysis) {
    let active = ctx.span_active(block.start_line, block.end_line);
    match &block.kind {
        SyntaxBlockKind::AtxHeading {
            level,
            prefix_bytes,
            closing_bytes,
            title,
            ..
        } => {
            out.headings.push(OutlineHeadingItem {
                level: usize::from(*level),
                title: title.clone(),
                byte_offset: block.byte_range.start,
                line_number: block.start_line as usize,
            });
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: prefix_bytes.clone(),
                kind: SyntaxTokenKind::HeadingHashes,
                is_revealed: active,
            });
            if let Some(close) = closing_bytes {
                out.syntax_fold_spans.push(SyntaxFoldSpan {
                    byte_range: close.clone(),
                    kind: SyntaxTokenKind::HeadingHashes,
                    is_revealed: active,
                });
            }
            if *level <= 2 {
                out.block_decorations.push(MarkdownBlockDecoration {
                    byte_range: block.byte_range.clone(),
                    line_number: block.start_line as usize,
                    kind: MarkdownBlockDecorationKind::HeadingUnderline {
                        level: usize::from(*level),
                    },
                });
            }
        }
        SyntaxBlockKind::SetextHeading {
            level,
            underline_bytes,
            title,
            ..
        } => {
            out.headings.push(OutlineHeadingItem {
                level: usize::from(*level),
                title: title.clone(),
                byte_offset: block.byte_range.start,
                line_number: block.start_line as usize,
            });
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: underline_bytes.clone(),
                kind: SyntaxTokenKind::HeadingHashes,
                is_revealed: active,
            });
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: block.byte_range.clone(),
                line_number: block.start_line as usize,
                kind: MarkdownBlockDecorationKind::HeadingUnderline {
                    level: usize::from(*level),
                },
            });
        }
        _ => {}
    }
}

fn project_blockquote_lines(
    lines: &[SyntaxSubLine],
    ctx: &ProjectionCtx<'_>,
    out: &mut MarkdownAnalysis,
) {
    for sub in lines {
        if let SyntaxSubLine::BlockquoteLine {
            line_number,
            nest_level,
            marker_bytes,
            ..
        } = sub
        {
            let active = ctx.span_active(*line_number, *line_number);
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: marker_bytes.clone(),
                kind: SyntaxTokenKind::BlockquoteMarker,
                is_revealed: active,
            });
            if let Some(l_info) = ctx.line_index().line(*line_number) {
                out.block_decorations.push(MarkdownBlockDecoration {
                    byte_range: l_info.byte_range.clone(),
                    line_number: *line_number as usize,
                    kind: MarkdownBlockDecorationKind::Blockquote {
                        nest_level: usize::from(*nest_level),
                    },
                });
            }
        }
    }
}

fn project_fenced_code_block(
    block: &SyntaxBlock,
    ctx: &ProjectionCtx<'_>,
    out: &mut MarkdownAnalysis,
) {
    let SyntaxBlockKind::FencedCode {
        has_closing_fence,
        language,
        open_fence_bytes,
        close_fence_bytes,
        body_lines,
        body_source,
        ..
    } = &block.kind
    else {
        return;
    };

    let fence_active = ctx.span_active(block.start_line, block.end_line);
    let open_active = ctx.span_active(block.start_line, block.start_line);
    out.syntax_fold_spans.push(SyntaxFoldSpan {
        byte_range: open_fence_bytes.clone(),
        kind: SyntaxTokenKind::CodeFenceDelimiter,
        is_revealed: open_active,
    });
    if let Some(s_info) = ctx.line_index().line(block.start_line) {
        out.block_decorations.push(MarkdownBlockDecoration {
            byte_range: s_info.byte_range.clone(),
            line_number: block.start_line as usize,
            kind: MarkdownBlockDecorationKind::CodeFenceStart {
                language: language.clone(),
            },
        });
    }

    for sub in body_lines {
        if let SyntaxSubLine::CodeLine { line_number, .. } = sub {
            if let Some(b_info) = ctx.line_index().line(*line_number) {
                out.block_decorations.push(MarkdownBlockDecoration {
                    byte_range: b_info.byte_range.clone(),
                    line_number: *line_number as usize,
                    kind: MarkdownBlockDecorationKind::CodeFenceBody {
                        language: language.clone(),
                    },
                });
            }
        }
    }

    if *has_closing_fence {
        if let Some(close_bytes) = close_fence_bytes {
            let close_active = ctx.span_active(block.end_line, block.end_line);
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: close_bytes.clone(),
                kind: SyntaxTokenKind::CodeFenceDelimiter,
                is_revealed: close_active,
            });
        }
        if let Some(e_info) = ctx.line_index().line(block.end_line) {
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: e_info.byte_range.clone(),
                line_number: block.end_line as usize,
                kind: MarkdownBlockDecorationKind::CodeFenceEnd,
            });
        }

        if ctx.render_diagrams {
            emit_rich_fenced_code_block(
                block,
                language,
                body_source,
                fence_active,
                ctx.is_dark,
                out,
            );
        }
    }
}

fn emit_rich_fenced_code_block(
    block: &SyntaxBlock,
    language: &str,
    body_source: &str,
    fence_active: bool,
    is_dark: bool,
    out: &mut MarkdownAnalysis,
) {
    let lower = language.to_ascii_lowercase();
    if lower == "mermaid" {
        let rendered = crate::mermaid::render_mermaid_to_svg(body_source, is_dark);
        out.block_decorations.push(MarkdownBlockDecoration {
            byte_range: block.byte_range.clone(),
            line_number: block.start_line as usize,
            kind: MarkdownBlockDecorationKind::MermaidBlock {
                source: body_source.to_string(),
                svg: rendered.svg,
                width: rendered.width,
                height: rendered.height,
                is_active: fence_active,
            },
        });
    } else if lower == "svg" || (lower == "xml" && body_source.trim_start().starts_with("<svg")) {
        if let Some((norm_svg, width, height)) = crate::mermaid::normalize_svg_markup(body_source) {
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: block.byte_range.clone(),
                line_number: block.start_line as usize,
                kind: MarkdownBlockDecorationKind::SvgBlock {
                    svg: norm_svg,
                    width,
                    height,
                    is_active: fence_active,
                },
            });
        }
    } else if lower == "carousel" {
        let slides = crate::markdown::carousel::split_carousel_slides(body_source);
        if !slides.is_empty() {
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: block.byte_range.clone(),
                line_number: block.start_line as usize,
                kind: MarkdownBlockDecorationKind::CarouselBlock {
                    slides,
                    is_active: fence_active,
                },
            });
        }
    }
}

fn project_display_math_block(
    block: &SyntaxBlock,
    ctx: &ProjectionCtx<'_>,
    out: &mut MarkdownAnalysis,
) {
    let SyntaxBlockKind::DisplayMath {
        has_closing_delimiter,
        is_single_line,
        open_delim_bytes,
        close_delim_bytes,
        latex,
        ..
    } = &block.kind
    else {
        return;
    };

    let math_active = ctx.span_active(block.start_line, block.end_line);
    let raw_active = ctx.raw_span_active(block.start_line, block.end_line);

    if *is_single_line {
        out.syntax_fold_spans.push(SyntaxFoldSpan {
            byte_range: open_delim_bytes.clone(),
            kind: SyntaxTokenKind::MathBlockDelimiter,
            is_revealed: math_active,
        });
        out.block_decorations.push(MarkdownBlockDecoration {
            byte_range: block.byte_range.clone(),
            line_number: block.start_line as usize,
            kind: MarkdownBlockDecorationKind::MathBlockRendered {
                latex: latex.clone(),
                is_active: math_active,
                dim_factor: ctx.dim_factor(raw_active),
            },
        });
    } else if *has_closing_delimiter {
        out.syntax_fold_spans.push(SyntaxFoldSpan {
            byte_range: open_delim_bytes.clone(),
            kind: SyntaxTokenKind::MathBlockDelimiter,
            is_revealed: math_active,
        });
        if let Some(close_bytes) = close_delim_bytes {
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: close_bytes.clone(),
                kind: SyntaxTokenKind::MathBlockDelimiter,
                is_revealed: math_active,
            });
        }
        out.block_decorations.push(MarkdownBlockDecoration {
            byte_range: block.byte_range.clone(),
            line_number: block.start_line as usize,
            kind: MarkdownBlockDecorationKind::MathBlockRendered {
                latex: latex.clone(),
                is_active: math_active,
                dim_factor: ctx.dim_factor(raw_active),
            },
        });
    } else {
        out.syntax_fold_spans.push(SyntaxFoldSpan {
            byte_range: open_delim_bytes.clone(),
            kind: SyntaxTokenKind::MathBlockDelimiter,
            is_revealed: ctx.span_active(block.start_line, block.start_line),
        });
    }
}

fn project_inline(inl: &SyntaxInline, ctx: &ProjectionCtx<'_>, out: &mut MarkdownAnalysis) {
    let active = ctx.span_active(inl.start_line, inl.end_line);
    let raw_active = ctx.raw_span_active(inl.start_line, inl.end_line);
    let ln = inl.start_line as usize;

    match &inl.kind {
        SyntaxInlineKind::Code {
            raw_backtick_open_bytes,
            raw_backtick_close_bytes,
            ..
        } => {
            push_fold_pair(
                out,
                raw_backtick_open_bytes,
                raw_backtick_close_bytes,
                SyntaxTokenKind::InlineCodeBackticks,
                active,
            );
            if raw_backtick_close_bytes.start > raw_backtick_open_bytes.end {
                out.block_decorations.push(MarkdownBlockDecoration {
                    byte_range: raw_backtick_open_bytes.end..raw_backtick_close_bytes.start,
                    line_number: ln,
                    kind: MarkdownBlockDecorationKind::InlineCode,
                });
            }
        }
        SyntaxInlineKind::Math { latex } => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::InlineMathDollar,
                active,
            );
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::InlineMathRendered {
                    latex: latex.clone(),
                    is_active: active,
                    dim_factor: ctx.dim_factor(raw_active),
                },
            });
        }
        SyntaxInlineKind::Highlight => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::HighlightMarker,
                active,
            );
        }
        SyntaxInlineKind::Emphasis => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::ItalicMarker,
                active,
            );
        }
        SyntaxInlineKind::Strong | SyntaxInlineKind::StrongEmphasis => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::BoldMarker,
                active,
            );
        }
        SyntaxInlineKind::Strikethrough => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::StrikethroughMarker,
                active,
            );
        }
        SyntaxInlineKind::Link { .. }
        | SyntaxInlineKind::AngleAutolink { .. }
        | SyntaxInlineKind::Image { .. }
        | SyntaxInlineKind::AnchorImage { .. }
        | SyntaxInlineKind::BareAutolink { .. }
        | SyntaxInlineKind::Escape { .. } => project_link_or_escape_inline(inl, active, ln, out),
        _ => project_html_inline(inl, active, ln, ctx.text, out),
    }
}

fn project_link_or_escape_inline(
    inl: &SyntaxInline,
    active: bool,
    ln: usize,
    out: &mut MarkdownAnalysis,
) {
    match &inl.kind {
        SyntaxInlineKind::Link { .. } | SyntaxInlineKind::AngleAutolink { .. } => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::LinkSyntax,
                active,
            );
        }
        SyntaxInlineKind::Image {
            alt, url, title, ..
        } => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::LinkSyntax,
                active,
            );
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::Image {
                    alt: alt.clone(),
                    url: url.clone(),
                    title: title.clone(),
                    width: None,
                    height: None,
                    is_html: false,
                    is_active: active,
                },
            });
        }
        SyntaxInlineKind::AnchorImage {
            alt,
            image_url,
            image_title,
            ..
        } => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::LinkSyntax,
                active,
            );
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::Image {
                    alt: alt.clone(),
                    url: image_url.clone(),
                    title: image_title.clone(),
                    width: None,
                    height: None,
                    is_html: false,
                    is_active: active,
                },
            });
        }
        SyntaxInlineKind::Escape { .. } => {
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: inl.open_bytes.clone(),
                kind: SyntaxTokenKind::LinkSyntax,
                is_revealed: active,
            });
        }
        _ => {}
    }
}

fn project_html_inline(
    inl: &SyntaxInline,
    active: bool,
    ln: usize,
    _text: &str,
    out: &mut MarkdownAnalysis,
) {
    match &inl.kind {
        SyntaxInlineKind::HtmlBr => {
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: inl.full_bytes.clone(),
                kind: SyntaxTokenKind::HtmlTag,
                is_revealed: active,
            });
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::HtmlInline {
                    tag: HtmlInlineTagKind::LineBreak,
                    content_range: inl.full_bytes.clone(),
                    is_active: active,
                },
            });
        }
        SyntaxInlineKind::HtmlSvg {
            normalized_svg,
            width,
            height,
        } => {
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: inl.full_bytes.clone(),
                kind: SyntaxTokenKind::HtmlTag,
                is_revealed: active,
            });
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::SvgBlock {
                    svg: normalized_svg.clone(),
                    width: *width,
                    height: *height,
                    is_active: active,
                },
            });
        }
        SyntaxInlineKind::HtmlMedia {
            src,
            alt,
            title,
            width,
            height,
            ..
        } => {
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: inl.full_bytes.clone(),
                kind: SyntaxTokenKind::HtmlTag,
                is_revealed: active,
            });
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::Image {
                    alt: alt.clone(),
                    url: src.clone(),
                    title: title.clone(),
                    width: *width,
                    height: *height,
                    is_html: true,
                    is_active: active,
                },
            });
        }
        SyntaxInlineKind::HtmlPaired { tag } => {
            push_fold_pair(
                out,
                &inl.open_bytes,
                &inl.close_bytes,
                SyntaxTokenKind::HtmlTag,
                active,
            );
            out.block_decorations.push(MarkdownBlockDecoration {
                byte_range: inl.full_bytes.clone(),
                line_number: ln,
                kind: MarkdownBlockDecorationKind::HtmlInline {
                    tag: *tag,
                    content_range: inl.inner_bytes.clone(),
                    is_active: active,
                },
            });
            if *tag == HtmlInlineTagKind::Code && !inl.inner_bytes.is_empty() {
                out.block_decorations.push(MarkdownBlockDecoration {
                    byte_range: inl.inner_bytes.clone(),
                    line_number: ln,
                    kind: MarkdownBlockDecorationKind::InlineCode,
                });
            }
        }
        SyntaxInlineKind::HtmlStandaloneFold { .. } => {
            out.syntax_fold_spans.push(SyntaxFoldSpan {
                byte_range: inl.open_bytes.clone(),
                kind: SyntaxTokenKind::HtmlTag,
                is_revealed: active,
            });
        }
        _ => {}
    }
}

fn push_fold_pair(
    out: &mut MarkdownAnalysis,
    open: &std::ops::Range<usize>,
    close: &std::ops::Range<usize>,
    kind: SyntaxTokenKind,
    is_revealed: bool,
) {
    if !open.is_empty() {
        out.syntax_fold_spans.push(SyntaxFoldSpan {
            byte_range: open.clone(),
            kind: kind.clone(),
            is_revealed,
        });
    }
    if !close.is_empty() {
        out.syntax_fold_spans.push(SyntaxFoldSpan {
            byte_range: close.clone(),
            kind,
            is_revealed,
        });
    }
}

fn finalize_analysis(text: &str, out: &mut MarkdownAnalysis) {
    out.headings.sort_by_key(|h| h.byte_offset);
    out.block_decorations.sort_by(|a, b| {
        a.line_number
            .cmp(&b.line_number)
            .then_with(|| a.byte_range.start.cmp(&b.byte_range.start))
    });
    out.task_checkboxes.sort_by_key(|cb| cb.byte_range.start);

    out.syntax_fold_spans.sort_by(|a, b| {
        a.byte_range
            .start
            .cmp(&b.byte_range.start)
            .then_with(|| b.byte_range.end.cmp(&a.byte_range.end))
    });
    let mut sanitized = Vec::with_capacity(out.syntax_fold_spans.len());
    let mut last_end = 0usize;
    for span in out.syntax_fold_spans.drain(..) {
        if span.byte_range.start < span.byte_range.end
            && span.byte_range.end <= text.len()
            && text.is_char_boundary(span.byte_range.start)
            && text.is_char_boundary(span.byte_range.end)
            && span.byte_range.start >= last_end
        {
            last_end = span.byte_range.end;
            sanitized.push(span);
        }
    }
    out.syntax_fold_spans = sanitized;
}

#![deny(warnings)]

#[cfg(not(target_arch = "wasm32"))]
pub mod ffi;
pub mod latex;
pub mod markdown;
pub mod math;
pub mod mermaid;
pub mod reflow;
pub mod stats;
pub mod theme;

pub use latex::{
    analyze_macro_template, classify_latex_line, normalize_display_math, parse_bibtex_entries,
    scan_latex_directives, scan_latex_inlines, BibEntryData, LatexDirectiveItem,
    LatexDirectiveKind, LatexInlineSpan, LatexInlineSpanKind, LatexLineClassification,
    LatexLineKind, MacroTemplateAnalysis, NormalizedDisplayMath,
};

pub use markdown::{
    analyze_markdown_document, analyze_markdown_document_with_options, apply_newline_at_cursor,
    compute_newline_continuation, edit_newline, edit_set_heading_level, edit_symmetric_delimiter,
    edit_toggle_heading_level, edit_toggle_task_checkbox, extract_xml_attr,
    has_markdown_block_context_syntax, html_block_renders_in_webview, parse_cmark_gfm_ast,
    parse_markdown_syntax, parse_markdown_syntax_default, render_gfm_to_html,
    render_markdown_to_html, replace_code_fence_language, set_heading_level_at_cursor,
    toggle_symmetric_delimiter, toggle_task_checkbox_at_cursor, CmarkAstAnalysis, CmarkBlockSpan,
    CmarkInlineSpan, HtmlInlineTagKind, LineIndex, MarkdownAnalysis, MarkdownBlockDecoration,
    MarkdownBlockDecorationKind, MarkdownSyntaxDocument, NewlineAction, OutlineHeadingItem,
    SpanEdit, SyntaxBlock, SyntaxBlockKind, SyntaxFoldSpan, SyntaxInline, SyntaxInlineKind,
    SyntaxTokenKind, TaskCheckboxSpan, Utf16Range,
};
pub use math::{
    layout_latex, plain_text_summary, MathDrawPrimitive, MathFontStyle, MathLayoutPlan,
};
pub use mermaid::{
    detect_mermaid_kind, normalize_svg_markup, render_mermaid_to_svg, MermaidDiagramKind,
    MermaidRenderResult,
};
pub use reflow::{reflow_markdown, reflow_paragraph_at_line, ParagraphReflow};
pub use stats::DocumentStats;
pub use theme::{language_accent_color, RgbaColor, ThemeId, ThemeMetrics};

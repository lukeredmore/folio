pub mod analyzer;
pub mod carousel;
pub mod cmark_sys;
pub(crate) mod cst_blocks;
pub(crate) mod cst_inlines;
pub mod cst_parser;
pub(crate) mod cst_postpass;
pub mod editing;
pub mod html_block_classify;
pub mod line_index;
pub mod newline;
pub mod syntax;
pub mod tables;
pub mod types;
pub mod wiki_blocks;
pub mod xml_attr;

pub use analyzer::{
    analyze_markdown_document, analyze_markdown_document_for_decorations,
    analyze_markdown_document_with_options,
};
pub use carousel::{is_carousel_slide_separator, split_carousel_slides};
pub use cmark_sys::{render_gfm_to_html, render_markdown_to_html, DEFAULT_GFM_EXTENSIONS};
pub use cst_parser::{parse_markdown_syntax, parse_markdown_syntax_default};
pub use editing::{
    apply_newline_at_cursor, edit_newline, edit_set_heading_level, edit_symmetric_delimiter,
    edit_toggle_heading_level, edit_toggle_task_checkbox, set_heading_level_at_cursor,
    snap_boundary_left, snap_boundary_right, toggle_symmetric_delimiter,
    toggle_task_checkbox_at_cursor, word_span_at, SpanEdit,
};
pub use html_block_classify::html_block_renders_in_webview;
pub use line_index::{
    strip_line_containers, LineIndex, LineInfo, StrippedLinePrefix, Utf16Range,
    DEFAULT_MAX_STYLED_LINE_UTF16_LEN,
};
pub use newline::{compute_newline_continuation, replace_code_fence_language};
pub use syntax::{
    DisplayMathLineRole, InnerAtxHeadingSpan, ListIndentSpec, MarkdownCheckpoint,
    MarkdownParagraphSpan, MarkdownSyntaxDocument, ParagraphLineRecord, SyntaxBlock,
    SyntaxBlockKind, SyntaxInline, SyntaxInlineKind, SyntaxSubLine, SyntaxTableCell,
    SyntaxTableRow, SyntaxWhitespaceKind, SyntaxWhitespaceSpan, TableColumnAlignment,
};
pub use tables::{
    has_markdown_block_context_syntax, is_gfm_table_candidate_line, is_gfm_table_delimiter_row,
    split_gfm_table_cells,
};
pub use types::{
    HtmlInlineTagKind, MarkdownAnalysis, MarkdownBlockDecoration, MarkdownBlockDecorationKind,
    NewlineAction, OutlineHeadingItem, SyntaxFoldSpan, SyntaxTokenKind, TaskCheckboxSpan,
};
pub use wiki_blocks::{scan_wiki_blocks, WikiBlockLines};
pub use xml_attr::extract_xml_attr;

use std::ops::Range;

use super::line_index::{LineIndex, Utf16Range};
use super::types::HtmlInlineTagKind;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MarkdownCheckpoint {
    pub line_number: u32,
    pub byte_offset: usize,
    pub utf16_offset: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MarkdownParagraphSpan {
    pub start_line: u32,
    pub end_line: u32,
    pub start_utf8_col: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TableColumnAlignment {
    None,
    Left,
    Center,
    Right,
}

impl TableColumnAlignment {
    #[must_use]
    pub const fn from_cmark_byte(byte: u8) -> Self {
        match byte {
            b'l' => Self::Left,
            b'c' => Self::Center,
            b'r' => Self::Right,
            _ => Self::None,
        }
    }

    #[must_use]
    pub const fn as_char(self) -> char {
        match self {
            Self::None => 'n',
            Self::Left => 'l',
            Self::Center => 'c',
            Self::Right => 'r',
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ListIndentSpec {
    pub indent_cols: u32,
    pub nest_level: u8,
    pub is_ordered: bool,
    pub is_task: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DisplayMathLineRole {
    SingleLine = 1,
    OpenDelimiter = 2,
    Body = 3,
    CloseDelimiter = 4,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParagraphLineRecord {
    pub line_number: u32,
    pub leading_ws_bytes: Range<usize>,
    pub leading_indent_cols: u16,
    pub body_bytes: Range<usize>,
    pub list_container: Option<ListIndentSpec>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct InnerAtxHeadingSpan {
    pub level: u8,
    pub prefix_bytes: Range<usize>,
    pub title_bytes: Range<usize>,
    pub closing_bytes: Option<Range<usize>>,
    pub title: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SyntaxSubLine {
    CodeLine {
        line_number: u32,
        leading_spaces: u16,
        stripped_prefix_bytes: Range<usize>,
        body_bytes: Range<usize>,
    },
    IndentedCodeLine {
        line_number: u32,
        indent_bytes: Range<usize>,
        body_bytes: Range<usize>,
    },
    BlockquoteLine {
        line_number: u32,
        nest_level: u8,
        marker_bytes: Range<usize>,
        body_bytes: Range<usize>,
        inner_atx: Option<InnerAtxHeadingSpan>,
    },
    ListContinuationLine {
        line_number: u32,
        indent_cols: u32,
        indent_bytes: Range<usize>,
        body_bytes: Range<usize>,
    },
    SetextTitleLine {
        line_number: u32,
        content_bytes: Range<usize>,
    },
    DisplayMathLine {
        line_number: u32,
        role: DisplayMathLineRole,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyntaxTableCell {
    pub leading_delimiter_bytes: Range<usize>,
    pub content_bytes: Range<usize>,
    pub trailing_spaces_bytes: Range<usize>,
    pub text: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyntaxTableRow {
    pub line_number: u32,
    pub line_bytes: Range<usize>,
    pub content_bytes: Range<usize>,
    pub is_header: bool,
    pub is_separator: bool,
    pub body_row_index: u32,
    pub closing_pipe_bytes: Option<Range<usize>>,
    pub cells: Vec<SyntaxTableCell>,
}

impl SyntaxTableRow {
    #[must_use]
    pub fn column_texts(&self) -> Vec<String> {
        self.cells.iter().map(|c| c.text.clone()).collect()
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum SyntaxBlockKind {
    AtxHeading {
        level: u8,
        prefix_bytes: Range<usize>,
        title_bytes: Range<usize>,
        closing_bytes: Option<Range<usize>>,
        title: String,
    },
    SetextHeading {
        level: u8,
        title_lines: Vec<SyntaxSubLine>,
        underline_line: u32,
        underline_bytes: Range<usize>,
        title: String,
    },
    FencedCode {
        has_closing_fence: bool,
        language: String,
        fence_char: u8,
        fence_len: u16,
        fence_offset: u16,
        open_fence_bytes: Range<usize>,
        close_fence_bytes: Option<Range<usize>>,
        body_lines: Vec<SyntaxSubLine>,
        body_source: String,
        enclosing_list: Option<ListIndentSpec>,
    },
    IndentedCode {
        lines: Vec<SyntaxSubLine>,
        body_source: String,
    },
    DisplayMath {
        has_closing_delimiter: bool,
        is_single_line: bool,
        open_delim_bytes: Range<usize>,
        close_delim_bytes: Option<Range<usize>>,
        latex: String,
        multiline_latex: String,
        lines: Vec<SyntaxSubLine>,
    },
    RawSvgBlock {
        is_single_line: bool,
        raw_svg_source: String,
        normalized_svg: Option<String>,
        width: f32,
        height: f32,
    },
    HtmlBlock {
        renders_in_webview: bool,
    },
    ThematicBreak,
    Blockquote {
        nest_level: u8,
        lines: Vec<SyntaxSubLine>,
    },
    ListItem {
        is_ordered: bool,
        item_number: u32,
        delimiter: Option<char>,
        is_tight: bool,
        is_task: bool,
        is_checked: bool,
        nest_level: u8,
        indent_cols: u32,
        leading_ws_bytes: Range<usize>,
        marker_symbol_bytes: Range<usize>,
        post_marker_ws_bytes: Range<usize>,
        box_bytes: Option<Range<usize>>,
        space_after_box_bytes: Option<Range<usize>>,
        body_bytes: Range<usize>,
        continuation_lines: Vec<SyntaxSubLine>,
    },
    LinkRefDef {
        prefix_bytes: Range<usize>,
        label_bytes: Range<usize>,
        dest_bytes: Range<usize>,
        title_bytes: Option<Range<usize>>,
        url: String,
        title: Option<String>,
    },
    Table {
        is_tentative_single_row: bool,
        has_closing_pipe: bool,
        alignments: Vec<TableColumnAlignment>,
        rows: Vec<SyntaxTableRow>,
    },
    Paragraph {
        start_utf8_col: u32,
        lines: Vec<ParagraphLineRecord>,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct SyntaxBlock {
    pub start_line: u32,
    pub end_line: u32,
    pub prefix_max_end_line: u32,
    pub in_blockquote: bool,
    pub in_webview_html_block: bool,
    pub byte_range: Range<usize>,
    pub content_byte_range: Range<usize>,
    pub kind: SyntaxBlockKind,
}

impl SyntaxBlock {
    #[must_use]
    pub fn utf16_range(&self, line_index: &LineIndex) -> Utf16Range {
        line_index.byte_range_to_utf16(self.byte_range.clone())
    }

    #[must_use]
    pub fn content_utf16_range(&self, line_index: &LineIndex) -> Utf16Range {
        line_index.byte_range_to_utf16(self.content_byte_range.clone())
    }
}

#[derive(Debug, Clone, PartialEq)]
pub enum SyntaxInlineKind {
    Code {
        literal: String,
        raw_backtick_open_bytes: Range<usize>,
        raw_backtick_close_bytes: Range<usize>,
        space_stripped: bool,
    },
    Math {
        latex: String,
    },
    Highlight,
    Emphasis,
    Strong,
    StrongEmphasis,
    Strikethrough,
    Link {
        url: String,
        title: Option<String>,
        is_reference: bool,
    },
    Image {
        alt: String,
        url: String,
        title: Option<String>,
        is_reference: bool,
    },
    AnchorImage {
        alt: String,
        image_url: String,
        image_title: Option<String>,
        link_url: String,
    },
    AngleAutolink {
        url: String,
    },
    BareAutolink {
        url: String,
    },
    Escape {
        escaped_char: char,
    },
    HtmlBr,
    HtmlSvg {
        normalized_svg: String,
        width: f32,
        height: f32,
    },
    HtmlMedia {
        is_video: bool,
        src: String,
        alt: String,
        title: Option<String>,
        width: Option<u32>,
        height: Option<u32>,
        explicit_width: Option<f32>,
        explicit_height: Option<f32>,
    },
    HtmlPaired {
        tag: HtmlInlineTagKind,
    },
    HtmlStandaloneFold {
        tag: HtmlInlineTagKind,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct SyntaxInline {
    pub start_line: u32,
    pub end_line: u32,
    pub prefix_max_end_line: u32,
    pub in_table_cell: bool,
    pub is_multiline_soft_joined: bool,
    pub in_webview_html_block: bool,
    pub full_bytes: Range<usize>,
    pub open_bytes: Range<usize>,
    pub inner_bytes: Range<usize>,
    pub close_bytes: Range<usize>,
    pub kind: SyntaxInlineKind,
}

impl SyntaxInline {
    #[must_use]
    pub fn new(
        line_index: &LineIndex,
        full_bytes: Range<usize>,
        open_bytes: Range<usize>,
        inner_bytes: Range<usize>,
        close_bytes: Range<usize>,
        kind: SyntaxInlineKind,
    ) -> Self {
        let start_line = line_index.line_for_byte(full_bytes.start);
        let end_line = if full_bytes.end > full_bytes.start {
            line_index.line_for_byte(full_bytes.end - 1)
        } else {
            start_line
        };
        Self {
            start_line,
            end_line,
            prefix_max_end_line: 0,
            in_table_cell: false,
            is_multiline_soft_joined: true,
            in_webview_html_block: false,
            full_bytes,
            open_bytes,
            inner_bytes,
            close_bytes,
            kind,
        }
    }

    #[must_use]
    pub fn full_utf16(&self, line_index: &LineIndex) -> Utf16Range {
        line_index.byte_range_to_utf16(self.full_bytes.clone())
    }

    #[must_use]
    pub fn open_utf16(&self, line_index: &LineIndex) -> Utf16Range {
        line_index.byte_range_to_utf16(self.open_bytes.clone())
    }

    #[must_use]
    pub fn inner_utf16(&self, line_index: &LineIndex) -> Utf16Range {
        line_index.byte_range_to_utf16(self.inner_bytes.clone())
    }

    #[must_use]
    pub fn close_utf16(&self, line_index: &LineIndex) -> Utf16Range {
        line_index.byte_range_to_utf16(self.close_bytes.clone())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyntaxWhitespaceKind {
    SoftLineBreak,
    HardLineBreak,
    JoinedContinuationEdge,
    InactiveProseCollapse,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SyntaxWhitespaceSpan {
    pub line_number: u32,
    pub in_webview_html_block: bool,
    pub byte_range: Range<usize>,
    pub kind: SyntaxWhitespaceKind,
}

#[derive(Debug, Clone)]
pub struct MarkdownSyntaxDocument {
    pub line_index: LineIndex,
    pub checkpoints: Vec<MarkdownCheckpoint>,
    pub paragraphs: Vec<MarkdownParagraphSpan>,
    pub blocks: Vec<SyntaxBlock>,
    pub inlines: Vec<SyntaxInline>,
    pub whitespace_spans: Vec<SyntaxWhitespaceSpan>,
}

impl MarkdownSyntaxDocument {
    pub fn blocks_overlapping_lines(
        &self,
        start_line: u32,
        end_line: u32,
    ) -> impl Iterator<Item = &SyntaxBlock> {
        let first = self
            .blocks
            .partition_point(|b| b.prefix_max_end_line < start_line);
        let last = self.blocks.partition_point(|b| b.start_line <= end_line);
        self.blocks[first..last]
            .iter()
            .filter(move |b| b.start_line <= end_line && b.end_line >= start_line)
    }

    pub fn inlines_overlapping_lines(
        &self,
        start_line: u32,
        end_line: u32,
    ) -> impl Iterator<Item = &SyntaxInline> {
        let first = self
            .inlines
            .partition_point(|inl| inl.prefix_max_end_line < start_line);
        let last = self
            .inlines
            .partition_point(|inl| inl.start_line <= end_line);
        self.inlines[first..last]
            .iter()
            .filter(move |inl| inl.start_line <= end_line && inl.end_line >= start_line)
    }
}

pub(crate) fn compute_block_prefix_max(blocks: &mut [SyntaxBlock]) {
    let mut max_end = 0u32;
    for block in blocks {
        max_end = max_end.max(block.end_line);
        block.prefix_max_end_line = max_end;
    }
}

pub(crate) fn compute_inline_prefix_max(inlines: &mut [SyntaxInline]) {
    let mut max_end = 0u32;
    for inline in inlines {
        max_end = max_end.max(inline.end_line);
        inline.prefix_max_end_line = max_end;
    }
}

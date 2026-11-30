#ifndef FOLIO_ENGINE_H
#define FOLIO_ENGINE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ============================================================================
// 1. Document Statistics
// ============================================================================

typedef struct OTDocumentStats {
    size_t words;
    size_t lines;
    size_t characters;
    size_t characters_without_spaces;
    size_t selected_words;
    size_t selected_characters;
    size_t reading_time_seconds;
} OTDocumentStats;

OTDocumentStats ot_engine_compute_stats(
    const char* text_utf8,
    bool has_selection,
    size_t sel_utf16_loc,
    size_t sel_utf16_len
);

// ============================================================================
// 2. 2D LaTeX Math Parser & Box Layout Engine
// ============================================================================

typedef enum OTMathFontStyle {
    OT_MATH_FONT_ITALIC_VARIABLE = 0,
    OT_MATH_FONT_ROMAN_UPRIGHT = 1,
    OT_MATH_FONT_BOLD_UPRIGHT = 2,
    OT_MATH_FONT_CALLIGRAPHIC = 3,
    OT_MATH_FONT_BLACKBOARD_BOLD = 4,
    OT_MATH_FONT_MONOSPACE = 5,
    OT_MATH_FONT_OPERATOR_SYMBOL = 6,
    OT_MATH_FONT_BIG_OPERATOR = 7
} OTMathFontStyle;

typedef enum OTMathCmdKind {
    OT_MATH_CMD_TEXT = 0,
    OT_MATH_CMD_RULE = 1,
    OT_MATH_CMD_RADICAL = 2,
    OT_MATH_CMD_DELIMITER = 3
} OTMathCmdKind;

typedef struct OTMathDrawCmd {
    uint32_t kind;        // OTMathCmdKind
    uint32_t font_style;  // OTMathFontStyle
    double x;             // Relative to layout box left
    double y;             // Relative to layout box baseline (+y is downward in flipped view)
    double width;
    double height;
    double font_size;
    double thickness;
    char* text;           // UTF-8 string (glyph run for TEXT, delimiter symbol for DELIMITER)
} OTMathDrawCmd;

typedef struct OTMathLayoutResult {
    double width;
    double ascent;
    double descent;
    OTMathDrawCmd* commands;
    size_t command_count;
} OTMathLayoutResult;

OTMathLayoutResult* ot_engine_layout_latex(
    const char* latex_utf8,
    double base_font_size,
    bool is_display_style
);

void ot_engine_free_math_layout(OTMathLayoutResult* result);

char* ot_engine_plain_text_latex(const char* latex_utf8);
void ot_engine_free_string(char* str);

// ============================================================================
// 3. Smart List Newline Continuation
// ============================================================================

typedef enum OTNewlineActionKind {
    OT_NEWLINE_DEFAULT = 0,
    OT_NEWLINE_CLEAR_EMPTY_LIST_LINE = 1,
    OT_NEWLINE_INSERT_PREFIX = 2
} OTNewlineActionKind;

typedef struct OTNewlineAction {
    uint32_t kind; // OTNewlineActionKind
    char* prefix;  // Non-null when kind == OT_NEWLINE_INSERT_PREFIX
} OTNewlineAction;

OTNewlineAction ot_engine_newline_continuation(const char* line_up_to_cursor_utf8);
void ot_engine_free_newline_action(OTNewlineAction action);

// ============================================================================
// 4. Theme Palette & Language Accent Colors
// ============================================================================

typedef struct OTRgbaColor {
    double r;
    double g;
    double b;
    double a;
} OTRgbaColor;

typedef struct OTThemeMetrics {
    bool is_dark;
    double base_font_size;
    double max_write_width;
    OTRgbaColor editor_bg;
    OTRgbaColor sidebar_bg;
    OTRgbaColor text_fg;
    OTRgbaColor heading_fg;
    OTRgbaColor secondary_text_fg;
    OTRgbaColor link_fg;
    OTRgbaColor code_bg;
    OTRgbaColor inline_code_fg;
    OTRgbaColor markdown_token_fg;
    OTRgbaColor blockquote_fg;
} OTThemeMetrics;

// theme_id: 0=Daylight, 1=Parchment, 2=Editorial, 3=Classic, 4=Modernist
OTThemeMetrics ot_engine_theme_metrics(uint32_t theme_id, bool is_dark);

OTRgbaColor ot_engine_language_accent_color(const char* language_utf8, bool is_dark);

// ============================================================================
// 5. CommonMark + GFM Spec Parser & AST / HTML Renderer (cmark-gfm)
// ============================================================================

typedef enum OTMarkdownBlockKind {
    OT_MD_BLOCK_HEADING = 1,
    OT_MD_BLOCK_CODE_BLOCK = 2,
    OT_MD_BLOCK_THEMATIC_BREAK = 3,
    OT_MD_BLOCK_BLOCK_QUOTE = 4,
    OT_MD_BLOCK_LIST_ITEM = 5,
    OT_MD_BLOCK_TABLE = 6,
    OT_MD_BLOCK_HTML_BLOCK = 7,
    OT_MD_BLOCK_PARAGRAPH = 8
} OTMarkdownBlockKind;

// Bitflags for OTMarkdownBlockSpan.flags:
// bit 0 (1): is_fenced (for CODE_BLOCK)
// bit 1 (2): is_setext (for HEADING)
// bit 2 (4): is_ordered (for LIST_ITEM)
// bit 3 (8): is_task (for LIST_ITEM)
// bit 4 (16): task_checked (for LIST_ITEM)
typedef struct OTMarkdownBlockSpan {
    uint32_t kind;          // OTMarkdownBlockKind
    uint32_t start_line;    // 1-based line number
    uint32_t start_column;  // 1-based UTF-8 column
    uint32_t end_line;      // 1-based line number
    uint32_t end_column;    // 1-based UTF-8 column
    uint32_t level;         // heading level (1..6), blockquote depth, or ordered list item number
    uint32_t flags;         // bitflags
    char* info;             // fence language, heading plain text, or table alignments ("lcrn")
} OTMarkdownBlockSpan;

typedef enum OTMarkdownInlineKind {
    OT_MD_INLINE_EMPH = 1,
    OT_MD_INLINE_STRONG = 2,
    OT_MD_INLINE_CODE = 3,
    OT_MD_INLINE_STRIKETHROUGH = 4,
    OT_MD_INLINE_LINK = 5,
    OT_MD_INLINE_IMAGE = 6,
    OT_MD_INLINE_HTML_INLINE = 7
} OTMarkdownInlineKind;

typedef struct OTMarkdownInlineSpan {
    uint32_t kind;          // OTMarkdownInlineKind
    uint32_t start_line;    // 1-based line number
    uint32_t start_column;  // 1-based UTF-8 column
    uint32_t end_line;      // 1-based line number
    uint32_t end_column;    // 1-based UTF-8 column
    char* url;              // Resolved link/image URL (including reference links)
    char* literal;          // Code/text literal or link label
} OTMarkdownInlineSpan;

typedef struct OTMarkdownAstResult {
    OTMarkdownBlockSpan* blocks;
    size_t block_count;
    OTMarkdownInlineSpan* inlines;
    size_t inline_count;
} OTMarkdownAstResult;

// Renders Markdown to HTML using the upstream cmark-gfm specification parser.
// Pass NULL for extensions_space_separated_utf8 to use default GFM extensions
// ("table strikethrough autolink tagfilter tasklist"), or "" for pure CommonMark.
// Free the returned string with ot_engine_free_string().
char* ot_engine_render_markdown_html(
    const char* markdown_utf8,
    const char* extensions_space_separated_utf8
);

// Parses Markdown into a CommonMark + GFM AST using cmark-gfm and returns all block
// and inline spans (including resolved reference links and indented code blocks).
// Free the returned result with ot_engine_free_markdown_ast().
OTMarkdownAstResult* ot_engine_parse_markdown_ast(const char* markdown_utf8);
void ot_engine_free_markdown_ast(OTMarkdownAstResult* result);

// ============================================================================
// 5b. Unified Zero-Rescan Flat UTF-16 Markdown CST & Token-Span Core
// ============================================================================

#define OT_UTF16_LOC_NONE UINT32_MAX

typedef struct OTUtf16Range {
    uint32_t loc; // 0-based UTF-16 code unit offset, or OT_UTF16_LOC_NONE when absent
    uint32_t len; // UTF-16 code unit length
} OTUtf16Range;

typedef struct OTStringSlice {
    uint32_t offset; // UTF-8 byte offset into OTMarkdownSyntaxResult.string_arena
    uint32_t len;    // UTF-8 byte length (0 when empty)
} OTStringSlice;

#define OT_MD_LINE_FLAG_IS_BLANK          (1u << 0)
#define OT_MD_LINE_FLAG_OVER_MAX_LEN      (1u << 1)
#define OT_MD_LINE_FLAG_IN_INDENTED_CODE  (1u << 2)
#define OT_MD_LINE_FLAG_HAS_CODE_INDENT   (1u << 3)

typedef struct OTMarkdownLineRecord {
    uint32_t line_number;       // 1-based (lines[i].line_number == i + 1)
    uint32_t flags;             // OT_MD_LINE_FLAG_*
    uint32_t indent_cols;       // 4-space tab-expanded leading indentation columns
    OTUtf16Range line_range;    // includes trailing \r\n or \n
    OTUtf16Range content_range; // stripped of trailing \r and \n
} OTMarkdownLineRecord;

typedef struct OTMarkdownCheckpoint {
    uint32_t line_number;       // 1-based
    OTUtf16Range line_range;    // includes trailing \r\n or \n
} OTMarkdownCheckpoint;

typedef struct OTMarkdownParagraphSpan {
    uint32_t start_line;        // 1-based, inclusive
    uint32_t end_line;          // 1-based, inclusive
    uint32_t start_utf8_col;    // 1-based UTF-8 byte column on start_line
} OTMarkdownParagraphSpan;

typedef enum OTMarkdownBlockSyntaxKind {
    OT_MD_SYNTAX_ATX_HEADING = 1,
    OT_MD_SYNTAX_SETEXT_HEADING = 2,
    OT_MD_SYNTAX_FENCED_CODE = 3,
    OT_MD_SYNTAX_INDENTED_CODE = 4,
    OT_MD_SYNTAX_DISPLAY_MATH = 5,
    OT_MD_SYNTAX_RAW_SVG_BLOCK = 6,
    OT_MD_SYNTAX_HTML_BLOCK = 7,
    OT_MD_SYNTAX_THEMATIC_BREAK = 8,
    OT_MD_SYNTAX_BLOCKQUOTE_LINE = 9,
    OT_MD_SYNTAX_LIST_ITEM_LINE = 10,
    OT_MD_SYNTAX_LINK_REF_DEF = 11,
    OT_MD_SYNTAX_PARAGRAPH_LINE = 12,
    OT_MD_SYNTAX_TABLE = 13
} OTMarkdownBlockSyntaxKind;

#define OT_MD_BLOCK_FLAG_HAS_CLOSING_DELIM     (1u << 0)
#define OT_MD_BLOCK_FLAG_IS_SINGLE_LINE        (1u << 1)
#define OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW    (1u << 2)
#define OT_MD_BLOCK_FLAG_IS_ORDERED            (1u << 3)
#define OT_MD_BLOCK_FLAG_IS_TASK               (1u << 4)
#define OT_MD_BLOCK_FLAG_IS_CHECKED            (1u << 5)
#define OT_MD_BLOCK_FLAG_STAR_BULLET           (1u << 6)
#define OT_MD_BLOCK_FLAG_HAS_LIST_CONTAINER    (1u << 7)
#define OT_MD_BLOCK_FLAG_IN_BLOCKQUOTE         (1u << 8)
#define OT_MD_BLOCK_FLAG_TENTATIVE_SINGLE_ROW  (1u << 9)
#define OT_MD_BLOCK_FLAG_HTML_BLOCK_FALLBACK   (1u << 10)

typedef struct OTMarkdownBlockRecord {
    uint32_t kind;                  // OTMarkdownBlockSyntaxKind
    uint32_t flags;                 // OT_MD_BLOCK_FLAG_*
    uint32_t start_line;            // 1-based
    uint32_t end_line;              // 1-based
    uint32_t prefix_max_end_line;   // running max(end_line) for O(log N + k) windowing
    uint16_t level;                 // heading 1..6, bq nest_level, list/container nest_level, or table num_cols
    uint16_t aux_u16;               // fence stripped_spaces, inner bq ATX level, list indent_cols, or para leading_indent_cols
    OTUtf16Range full_range;        // block or lineRange (with \n)
    OTUtf16Range content_range;     // stripped line content or block sourceRange (without trailing \n)
    OTUtf16Range range_a;           // ATX: prefix; Setext: underline lineRange; Bq: marker; List/Para: leadingWS; RefDef: prefix; Fence/Math: openDelim
    OTUtf16Range range_b;           // ATX: title; Setext: underline contentRange; List: markerSymbol; RefDef: dest; Fence/Math: closeDelim
    OTUtf16Range range_c;           // ATX: closingSuffix; Bq: innerHeadingPrefix; List: postMarkerWS; RefDef: title
    OTUtf16Range range_d;           // Task List: boxRange ([ ]/[x]); Bq inner ATX: closingSuffix
    OTUtf16Range range_e;           // Task List: spaceAfterBoxRange
    OTUtf16Range body_range;        // List/Task/Bq/Para inline prose body range
    uint32_t child_first;           // Table: first index in table_rows; Fenced/Indented/Math/SVG/HTML/Setext: first index in sub_lines
    uint32_t child_count;           // count of table_rows or sub_lines
    OTStringSlice primary_text;     // Heading: title; Fence: language; Math: multiline_latex; SVG: raw_svg_source; Table: alignments ("lcrn")
    OTStringSlice secondary_text;   // Mermaid/SVG Fence: trimmed body_source; RefDef: resolved url
} OTMarkdownBlockRecord;

typedef enum OTMarkdownSubLineRole {
    OT_MD_SUBLINE_SETEXT_TITLE = 1,
    OT_MD_SUBLINE_FENCE_OPEN = 2,
    OT_MD_SUBLINE_FENCE_BODY = 3,
    OT_MD_SUBLINE_FENCE_CLOSE = 4,
    OT_MD_SUBLINE_INDENTED_CODE = 5,
    OT_MD_SUBLINE_MATH_SINGLE = 6,
    OT_MD_SUBLINE_MATH_OPEN = 7,
    OT_MD_SUBLINE_MATH_BODY = 8,
    OT_MD_SUBLINE_MATH_CLOSE = 9,
    OT_MD_SUBLINE_SVG_LINE = 10,
    OT_MD_SUBLINE_HTML_LINE = 11
} OTMarkdownSubLineRole;

typedef struct OTMarkdownSubLine {
    uint32_t line_number;
    uint16_t role;                  // OTMarkdownSubLineRole
    uint16_t aux_u16;               // leading_spaces for FENCE_OPEN / FENCE_BODY / FENCE_CLOSE
    OTUtf16Range line_range;
    OTUtf16Range content_range;
} OTMarkdownSubLine;

#define OT_MD_TABLE_ROW_FLAG_HEADER    (1u << 0)
#define OT_MD_TABLE_ROW_FLAG_SEPARATOR (1u << 1)

typedef struct OTMarkdownTableRow {
    uint32_t line_number;
    uint32_t flags;                 // OT_MD_TABLE_ROW_FLAG_*
    uint32_t body_row_index;
    OTUtf16Range line_range;
    OTUtf16Range content_range;
    OTUtf16Range closing_pipe_range;
    uint32_t cell_first;
    uint32_t cell_count;
} OTMarkdownTableRow;

typedef struct OTMarkdownTableCell {
    OTUtf16Range leading_delimiter_range;
    OTUtf16Range content_range;
    OTUtf16Range trailing_spaces_range;
} OTMarkdownTableCell;

typedef enum OTMarkdownInlineSyntaxKind {
    OT_MD_INL_CODE = 1,
    OT_MD_INL_MATH = 2,
    OT_MD_INL_ESCAPE = 3,
    OT_MD_INL_LINK = 4,             // inline + reference links
    OT_MD_INL_IMAGE = 5,            // inline + reference + anchor images
    OT_MD_INL_ANGLE_AUTOLINK = 6,
    OT_MD_INL_BARE_AUTOLINK = 7,
    OT_MD_INL_HTML_BR = 8,
    OT_MD_INL_HTML_MEDIA = 9,       // <img> / <video>
    OT_MD_INL_HTML_PAIRED = 10,     // <kbd>, <mark>, <sup/sub>, <u/s/b/i/code/summary/span>
    OT_MD_INL_HTML_DETAILS = 11,    // standalone <details...>, </details>, <summary...>, </summary>
    OT_MD_INL_EMPH = 12,
    OT_MD_INL_STRONG = 13,
    OT_MD_INL_STRONG_EMPH = 14,
    OT_MD_INL_STRIKETHROUGH = 15,
    OT_MD_INL_HIGHLIGHT = 16,
    OT_MD_INL_HTML_SVG = 17
} OTMarkdownInlineSyntaxKind;

typedef enum OTMarkdownHtmlTagSubtype {
    OT_MD_HTML_TAG_NONE = 0,
    OT_MD_HTML_TAG_KBD = 1,
    OT_MD_HTML_TAG_UNDERLINE = 2,
    OT_MD_HTML_TAG_STRIKETHROUGH = 3,
    OT_MD_HTML_TAG_MARK = 4,
    OT_MD_HTML_TAG_SUPERSCRIPT = 5,
    OT_MD_HTML_TAG_SUBSCRIPT = 6,
    OT_MD_HTML_TAG_BOLD = 7,
    OT_MD_HTML_TAG_ITALIC = 8,
    OT_MD_HTML_TAG_CODE = 9,
    OT_MD_HTML_TAG_DETAILS = 10,
    OT_MD_HTML_TAG_SUMMARY = 11,
    OT_MD_HTML_TAG_SPAN = 12
} OTMarkdownHtmlTagSubtype;

#define OT_MD_INL_HTML_SUBTYPE_MASK          0xFFu
#define OT_MD_INL_FLAG_IS_VIDEO              (1u << 8)
#define OT_MD_INL_FLAG_IS_REFERENCE          (1u << 9)
#define OT_MD_INL_FLAG_IS_ANCHOR_IMAGE       (1u << 10)
#define OT_MD_INL_FLAG_SPACE_STRIPPED        (1u << 11)
#define OT_MD_INL_FLAG_IN_TABLE_CELL         (1u << 12)
#define OT_MD_INL_FLAG_MULTILINE_SOFT_JOINED (1u << 13)
#define OT_MD_INL_FLAG_HTML_BLOCK_FALLBACK   (1u << 14)

typedef struct OTMarkdownInlineRecord {
    uint32_t kind;                  // OTMarkdownInlineSyntaxKind
    uint32_t flags;                 // OT_MD_INL_*
    uint32_t start_line;            // 1-based
    uint32_t end_line;              // 1-based
    uint32_t prefix_max_end_line;   // running max(end_line) for O(log N + k) windowing
    OTUtf16Range full_range;
    OTUtf16Range open_range;
    OTUtf16Range inner_range;
    OTUtf16Range close_range;       // closing delimiter or link/image trailingSyntaxRange
    OTStringSlice primary_str;      // url / src / latex / code literal / normalized svg
    OTStringSlice secondary_str;    // image/media alt or link title
    float explicit_width;           // <= 0 if unset
    float explicit_height;          // <= 0 if unset
} OTMarkdownInlineRecord;

typedef enum OTMarkdownWhitespaceKind {
    OT_MD_WS_SOFT_LINE_BREAK = 1,
    OT_MD_WS_JOINED_CONTINUATION_EDGE = 2,
    OT_MD_WS_INACTIVE_COLLAPSE = 3,
    OT_MD_WS_HARD_LINE_BREAK = 4
} OTMarkdownWhitespaceKind;

#define OT_MD_WS_FLAG_HTML_BLOCK_FALLBACK (1u << 0)

typedef struct OTMarkdownWhitespaceSpan {
    uint32_t kind;                  // OTMarkdownWhitespaceKind
    uint32_t flags;                 // OT_MD_WS_FLAG_*
    uint32_t line_number;           // 1-based
    OTUtf16Range range;
} OTMarkdownWhitespaceSpan;

typedef struct OTMarkdownSyntaxResult {
    OTMarkdownLineRecord* lines;
    size_t line_count;
    OTMarkdownCheckpoint* checkpoints;
    size_t checkpoint_count;
    OTMarkdownParagraphSpan* paragraphs;
    size_t paragraph_count;
    OTMarkdownBlockRecord* blocks;
    size_t block_count;
    OTMarkdownSubLine* sub_lines;
    size_t sub_line_count;
    OTMarkdownTableRow* table_rows;
    size_t table_row_count;
    OTMarkdownTableCell* table_cells;
    size_t table_cell_count;
    OTMarkdownInlineRecord* inlines;
    size_t inline_count;
    OTMarkdownWhitespaceSpan* whitespace;
    size_t whitespace_count;
    char* string_arena;
    size_t string_arena_len;
} OTMarkdownSyntaxResult;

typedef struct OTMarkdownLineRegion {
    uint32_t old_start_line;
    uint32_t old_end_line; // UINT32_MAX for EOF
    uint32_t new_start_line;
    uint32_t new_end_line; // UINT32_MAX for EOF
} OTMarkdownLineRegion;

OTMarkdownSyntaxResult* ot_engine_parse_markdown_syntax(
    const char* markdown_utf8,
    bool source_code_mode,
    uint32_t max_styled_line_utf16_len
);
void ot_engine_free_markdown_syntax(OTMarkdownSyntaxResult* result);

bool ot_engine_markdown_matches_outside_regions(
    const OTMarkdownSyntaxResult* old_syntax,
    const OTMarkdownSyntaxResult* new_syntax,
    const OTMarkdownLineRegion* regions,
    size_t region_count,
    int32_t utf16_delta_after_edit,
    int32_t line_delta_after_edit,
    uint32_t old_boundary_utf16,
    uint32_t old_boundary_line
);

bool ot_engine_has_markdown_block_context_syntax(
    const char* slice_utf8,
    bool starts_document
);

// ============================================================================
// 6. Markdown Source Reflow (paragraph hard-wrap)
// ============================================================================

typedef struct OTParagraphReflow {
    bool found;
    uint32_t start_line;   // 1-based, inclusive
    uint32_t end_line;     // 1-based, inclusive
    char* replacement;     // Non-null when found; replaces lines start_line...end_line
} OTParagraphReflow;

// Rewraps the paragraph that contains the 1-based `line` to `width` columns.
// Free the returned value with ot_engine_free_paragraph_reflow().
OTParagraphReflow ot_engine_reflow_paragraph_at_line(const char* markdown_utf8, uint32_t line, uint32_t width);
void ot_engine_free_paragraph_reflow(OTParagraphReflow result);

// Rewraps every paragraph in the document to `width` columns.
// Free the returned string with ot_engine_free_string().
char* ot_engine_reflow_markdown(const char* markdown_utf8, uint32_t width);

// ============================================================================
// 7. Mermaid Diagram & SVG Renderer
// ============================================================================

typedef struct OTMermaidRenderResult {
    char* svg;
    double width;
    double height;
} OTMermaidRenderResult;

// Renders a Mermaid diagram source string into a standalone SVG with intrinsic dimensions.
// Free the returned result with ot_engine_free_mermaid_result().
OTMermaidRenderResult* ot_engine_render_mermaid_svg(
    const char* mermaid_utf8,
    bool is_dark
);

// Validates and normalizes an inline or fenced <svg>...</svg> string and extracts its dimensions.
// Returns NULL if the input does not contain valid <svg>...</svg> markup.
// Free the returned result with ot_engine_free_mermaid_result().
OTMermaidRenderResult* ot_engine_normalize_svg(const char* svg_utf8);

void ot_engine_free_mermaid_result(OTMermaidRenderResult* result);

// ============================================================================
// 8. Shared Cursor-Aware Markdown Editing Transformations
// ============================================================================

typedef struct OTCursorEditResult {
    char* text;
    size_t cursor_byte;
} OTCursorEditResult;

OTCursorEditResult ot_engine_apply_newline_at_cursor(const char* markdown_utf8, size_t cursor_byte);
OTCursorEditResult ot_engine_toggle_symmetric_delimiter(
    const char* markdown_utf8,
    size_t cursor_byte,
    const char* delimiter_utf8
);
OTCursorEditResult ot_engine_set_heading_level_at_cursor(
    const char* markdown_utf8,
    size_t cursor_byte,
    uint8_t level
);
OTCursorEditResult ot_engine_toggle_task_checkbox_at_cursor(
    const char* markdown_utf8,
    size_t cursor_byte
);
void ot_engine_free_cursor_edit(OTCursorEditResult result);

typedef struct OTSpanEditResult {
    char* replacement;
    size_t replace_loc;
    size_t replace_len;
    size_t select_loc;
    size_t select_len;
} OTSpanEditResult;

OTSpanEditResult ot_engine_edit_newline_utf8(
    const char* markdown_utf8,
    size_t sel_byte_loc,
    size_t sel_byte_len
);
OTSpanEditResult ot_engine_edit_symmetric_delimiter_utf8(
    const char* markdown_utf8,
    size_t sel_byte_loc,
    size_t sel_byte_len,
    const char* delimiter_utf8
);
OTSpanEditResult ot_engine_edit_heading_level_utf8(
    const char* markdown_utf8,
    size_t sel_byte_loc,
    size_t sel_byte_len,
    uint8_t level,
    bool toggle_same_level
);
OTSpanEditResult ot_engine_edit_task_checkbox_utf8(
    const char* markdown_utf8,
    size_t sel_byte_loc,
    size_t sel_byte_len
);

OTSpanEditResult ot_engine_edit_newline_utf16(
    const char* markdown_utf8,
    size_t sel_utf16_loc,
    size_t sel_utf16_len
);
OTSpanEditResult ot_engine_edit_symmetric_delimiter_utf16(
    const char* markdown_utf8,
    size_t sel_utf16_loc,
    size_t sel_utf16_len,
    const char* delimiter_utf8
);
OTSpanEditResult ot_engine_edit_heading_level_utf16(
    const char* markdown_utf8,
    size_t sel_utf16_loc,
    size_t sel_utf16_len,
    uint8_t level,
    bool toggle_same_level
);
OTSpanEditResult ot_engine_edit_task_checkbox_utf16(
    const char* markdown_utf8,
    size_t sel_utf16_loc,
    size_t sel_utf16_len
);
void ot_engine_free_span_edit(OTSpanEditResult result);

// ============================================================================
// 9. LaTeX CST / Single-Pass Line & Inline Scanner
// ============================================================================

typedef struct OTLatexInlineSpan {
    uint32_t kind;
    size_t full_loc;
    size_t full_len;
    size_t open_loc;
    size_t open_len;
    size_t inner_loc;
    size_t inner_len;
    size_t close_loc;
    size_t close_len;
    char* cmd;
    char* arg;
} OTLatexInlineSpan;

typedef struct OTLatexInlineScanResult {
    OTLatexInlineSpan* spans;
    size_t span_count;
} OTLatexInlineScanResult;

OTLatexInlineScanResult* ot_engine_scan_latex_inlines(const char* line_utf8);
void ot_engine_free_latex_inlines(OTLatexInlineScanResult* res);

typedef struct OTLatexDirectiveItem {
    uint32_t kind;
    bool starred;
    char* cmd;
    char* opt_arg;
    char* arg1;
    char* arg2;
    char* arg3;
} OTLatexDirectiveItem;

typedef struct OTLatexDirectivesResult {
    OTLatexDirectiveItem* items;
    size_t count;
} OTLatexDirectivesResult;

OTLatexDirectivesResult* ot_engine_scan_latex_directives(const char* line_utf8, bool is_preamble);
void ot_engine_free_latex_directives(OTLatexDirectivesResult* res);

typedef struct OTLatexLineClassification {
    uint32_t kind;
    bool has_opt_arg;
    size_t open_loc;
    size_t open_len;
    size_t opt_loc;
    size_t opt_len;
    size_t space_loc;
    size_t space_len;
    size_t body_loc;
    size_t body_len;
    size_t close_loc;
    size_t close_len;
    char* cmd;
    char* opt_arg;
    char* arg1;
} OTLatexLineClassification;

OTLatexLineClassification ot_engine_classify_latex_line(const char* line_utf8);
void ot_engine_free_latex_line_classification(OTLatexLineClassification res);

typedef struct OTMacroTemplateAnalysis {
    bool shows_body;
    uint32_t heading_level;
    char* color_name;
    char* prefix_label;
    char* vspace_args;
} OTMacroTemplateAnalysis;

OTMacroTemplateAnalysis ot_engine_analyze_macro_template(
    const char* active_utf8,
    const char* placeholder_utf8
);
void ot_engine_free_macro_template_analysis(OTMacroTemplateAnalysis res);

typedef struct OTNormalizedDisplayMath {
    char* cleaned_latex;
    char* explicit_tag;
} OTNormalizedDisplayMath;

OTNormalizedDisplayMath ot_engine_normalize_display_math(
    const char* raw_utf8,
    const char* env_utf8
);
void ot_engine_free_normalized_display_math(OTNormalizedDisplayMath res);

typedef struct OTBibEntry {
    char* key;
    char* entry_type;
    char* author;
    char* year;
    char* title;
    size_t utf16_loc;
} OTBibEntry;

typedef struct OTBibParseResult {
    OTBibEntry* entries;
    size_t count;
} OTBibParseResult;

OTBibParseResult* ot_engine_parse_bibtex(const char* content_utf8);
void ot_engine_free_bibtex(OTBibParseResult* res);

#ifdef __cplusplus
}
#endif

#endif // FOLIO_ENGINE_H

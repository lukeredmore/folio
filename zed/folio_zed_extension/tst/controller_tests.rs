use folio_zed_extension::{
    cycle_code_block_language, dispatch_preview_command, evaluate_markdown_keystroke,
    extract_html_attr, next_word_boundary, percent_decode_str, prev_word_boundary,
    surrounding_code_span_delimiters, toggle_heading_level, toggle_inline_delimiter,
    KeystrokeDecision, KeystrokeInput,
};

#[test]
fn test_toggle_inline_delimiter_shortcuts() {
    let (range, repl, sel) = toggle_inline_delimiter("hello world", 0, 5, "**");
    assert_eq!(range, 0..5);
    assert_eq!(repl, "**hello**");
    assert_eq!(sel, 2..7);

    let (range, repl, sel) = toggle_inline_delimiter("**hello** world", 2, 7, "**");
    assert_eq!(range, 0..9);
    assert_eq!(repl, "hello");
    assert_eq!(sel, 0..5);

    let (range, repl, sel) = toggle_inline_delimiter("hello world", 2, 2, "*");
    assert_eq!(range, 0..5);
    assert_eq!(repl, "*hello*");
    assert_eq!(sel, 3..3);

    let (range, repl, sel) = toggle_inline_delimiter("*hello* world", 3, 3, "*");
    assert_eq!(range, 0..7);
    assert_eq!(repl, "hello");
    assert_eq!(sel, 2..2);

    let (range, repl, sel) = toggle_inline_delimiter("**bold**", 2, 6, "*");
    assert_eq!(range, 2..6);
    assert_eq!(repl, "*bold*");
    assert_eq!(sel, 3..7);
}

#[test]
fn test_heading_and_code_span_helpers() {
    let (range, repl, sel) = toggle_heading_level("Title\nBody", 2, 2);
    assert_eq!(range, 0..0);
    assert_eq!(repl, "## ");
    assert_eq!(sel, 5..5);

    let (range, repl, sel) = toggle_heading_level("## Title\nBody", 5, 2);
    assert_eq!(range, 0..3);
    assert_eq!(repl, "");
    assert_eq!(sel, 2..2);

    let src = "Use `cargo test` now";
    let (open, close) = surrounding_code_span_delimiters(src, &(5..15)).unwrap();
    assert_eq!(&src[open], "`");
    assert_eq!(&src[close], "`");

    let utf8_src = "Héllo 世界";
    let (range, repl, _) = toggle_inline_delimiter(utf8_src, 2, 2, "**");
    assert!(utf8_src.is_char_boundary(range.start));
    assert!(utf8_src.is_char_boundary(range.end));
    assert_eq!(repl, "**Héllo**");
}

#[test]
fn test_word_navigation_and_html_helpers() {
    let src = "hello_world foo";
    assert_eq!(next_word_boundary(src, 0), 11);
    assert_eq!(prev_word_boundary(src, 15), 12);
    assert_eq!(
        extract_html_attr("<img src=\"pic.png\" width='50%'/>", "src").as_deref(),
        Some("pic.png")
    );
    assert_eq!(
        extract_html_attr("<img src=\"pic.png\" width='50%'/>", "width").as_deref(),
        Some("50%")
    );
    assert_eq!(
        extract_html_attr("<svg stroke-width=\"1.5\" width=\"400\">", "width").as_deref(),
        Some("400")
    );
    assert_eq!(percent_decode_str("%3Csvg%20id%3D1%3E"), "<svg id=1>");

    let fenced = "```rust\nfn main() {}\n```";
    let (range, line) = cycle_code_block_language(fenced, 0..fenced.len(), "rust").unwrap();
    assert_eq!(range, 0..7);
    assert_eq!(line, "```python");
}

#[test]
fn test_keystroke_controller_and_preview_bridge_roundtrip() {
    let src = "- item 1";
    let enter_decision = evaluate_markdown_keystroke(
        src,
        8..8,
        8,
        8,
        &KeystrokeInput {
            key: "enter",
            platform: false,
            control: false,
            alt: false,
            shift: false,
            function: false,
        },
    );
    assert_eq!(
        enter_decision,
        KeystrokeDecision::SourceEdit {
            edit_range: 8..8,
            replacement: "\n- ".to_string(),
            post_selection: None,
        }
    );

    let res = dispatch_preview_command(
        "evaluate_keystroke",
        &[
            src.to_string(),
            "2".to_string(),
            "6".to_string(),
            "6".to_string(),
            "2".to_string(),
            "b".to_string(),
            "1".to_string(),
        ],
    )
    .unwrap();
    assert_eq!(res, "6\t2\t6\t1\t4\t8\n**item**");

    let delims = dispatch_preview_command(
        "surrounding_code_span_delimiters",
        &["a `x` b".to_string(), "3".to_string(), "4".to_string()],
    )
    .unwrap();
    assert_eq!(delims, "1\t2\t3\t4\t5");

    let block = "```rust\nx\n```";
    let edit = dispatch_preview_command(
        "cycle_code_block_language",
        &[
            block.to_string(),
            "0".to_string(),
            block.len().to_string(),
            "rust".to_string(),
        ],
    )
    .unwrap();
    assert_eq!(edit, "1\t0\t7\n```python");

    let attr = dispatch_preview_command(
        "extract_html_attr",
        &["<img src=\"a.svg\">".to_string(), "src".to_string()],
    )
    .unwrap();
    assert_eq!(attr, "1\na.svg");

    let dec = dispatch_preview_command("percent_decode", &["%3Csvg%3E".to_string()]).unwrap();
    assert_eq!(dec, "<svg>");

    let math = dispatch_preview_command(
        "build_math_canvas",
        &[
            "\\frac{a}{b}".to_string(),
            "16.0".to_string(),
            "1".to_string(),
        ],
    )
    .unwrap();
    assert!(math.contains("G\t"));
    assert!(math.contains("R\t"));
}

#[test]
fn test_keystroke_controller_utf8_highlight_heading_zero_and_checkbox_shortcuts() {
    let cafe_italic = evaluate_markdown_keystroke(
        "café world",
        5..5,
        5,
        5,
        &KeystrokeInput {
            key: "i",
            platform: true,
            control: false,
            alt: false,
            shift: false,
            function: false,
        },
    );
    assert_eq!(
        cafe_italic,
        KeystrokeDecision::SourceEdit {
            edit_range: 0..5,
            replacement: "*café*".to_string(),
            post_selection: Some(6..6),
        }
    );

    let highlight = evaluate_markdown_keystroke(
        "focus term",
        6..10,
        10,
        6,
        &KeystrokeInput {
            key: "h",
            platform: true,
            control: false,
            alt: false,
            shift: true,
            function: false,
        },
    );
    assert_eq!(
        highlight,
        KeystrokeDecision::SourceEdit {
            edit_range: 6..10,
            replacement: "==term==".to_string(),
            post_selection: Some(8..12),
        }
    );

    let strip_h = evaluate_markdown_keystroke(
        "### Heading",
        5..5,
        5,
        5,
        &KeystrokeInput {
            key: "0",
            platform: true,
            control: false,
            alt: false,
            shift: false,
            function: false,
        },
    );
    assert_eq!(
        strip_h,
        KeystrokeDecision::SourceEdit {
            edit_range: 0..4,
            replacement: String::new(),
            post_selection: Some(1..1),
        }
    );

    let checkbox = evaluate_markdown_keystroke(
        "- [ ] Ship Zed",
        7..7,
        7,
        7,
        &KeystrokeInput {
            key: "enter",
            platform: true,
            control: false,
            alt: false,
            shift: false,
            function: false,
        },
    );
    assert_eq!(
        checkbox,
        KeystrokeDecision::SourceEdit {
            edit_range: 2..5,
            replacement: "[x]".to_string(),
            post_selection: Some(7..7),
        }
    );
}

#[test]
fn test_math_canvas_fraction_y_positions_and_unicode_navigation_and_tab_cursor() {
    use folio_zed_extension::{build_gpui_math_canvas, math_descriptor_to_canvas};

    let desc = build_gpui_math_canvas(r"\frac{1}{2}", 16.0, false);
    let canvas = math_descriptor_to_canvas(&desc, 0xFF_FF_FF_FF, None);
    let num_y = canvas
        .glyph_runs
        .iter()
        .find(|g| g.text == "1")
        .expect("numerator 1")
        .y;
    let den_y = canvas
        .glyph_runs
        .iter()
        .find(|g| g.text == "2")
        .expect("denominator 2")
        .y;
    let bar_y = canvas.quads.first().expect("fraction bar").y;
    assert!(
        num_y < bar_y && bar_y < den_y,
        "expected num_y ({num_y}) < bar_y ({bar_y}) < den_y ({den_y})"
    );
    assert!(bar_y > 0.0);

    let plain = |key| KeystrokeInput {
        key,
        platform: false,
        control: false,
        alt: false,
        shift: false,
        function: false,
    };

    // "😀abc\n0123456": line 2 starts at byte 8; cursor after "😀a" (byte 5, char col 2) -> down lands at '2' (byte 10)
    let emoji_doc = "😀abc\n0123456";
    assert_eq!(
        evaluate_markdown_keystroke(emoji_doc, 5..5, 5, 5, &plain("down")),
        KeystrokeDecision::SelectRange(10..10)
    );
    assert_eq!(
        evaluate_markdown_keystroke(emoji_doc, 10..10, 10, 10, &plain("up")),
        KeystrokeDecision::SelectRange(5..5)
    );

    // CRLF End lands before '\r'
    assert_eq!(
        evaluate_markdown_keystroke("abc\r\ndef", 0..0, 0, 0, &plain("end")),
        KeystrokeDecision::SelectRange(3..3)
    );

    // Tab and Shift+Tab on list line keep cursor offset shifted with the text,
    // while prose starting with a decimal number ("3.14") inserts spaces at the cursor.
    assert_eq!(
        evaluate_markdown_keystroke("- item", 6..6, 6, 6, &plain("tab")),
        KeystrokeDecision::SourceEdit {
            edit_range: 0..0,
            replacement: "  ".to_string(),
            post_selection: Some(8..8),
        }
    );
    assert_eq!(
        evaluate_markdown_keystroke("1) item", 7..7, 7, 7, &plain("tab")),
        KeystrokeDecision::SourceEdit {
            edit_range: 0..0,
            replacement: "  ".to_string(),
            post_selection: Some(9..9),
        }
    );
    assert_eq!(
        evaluate_markdown_keystroke("3.14 is pi", 4..4, 4, 4, &plain("tab")),
        KeystrokeDecision::SourceEdit {
            edit_range: 4..4,
            replacement: "  ".to_string(),
            post_selection: Some(6..6),
        }
    );
    let shift_tab = KeystrokeInput {
        shift: true,
        ..plain("tab")
    };
    assert_eq!(
        evaluate_markdown_keystroke(" - item", 7..7, 7, 7, &shift_tab),
        KeystrokeDecision::SourceEdit {
            edit_range: 0..1,
            replacement: String::new(),
            post_selection: Some(6..6),
        }
    );
}

#[test]
fn test_tab_selection_indent_and_code_span_delimiters_matching() {
    let plain = |key: &'static str| KeystrokeInput {
        key,
        platform: false,
        control: false,
        alt: false,
        shift: false,
        function: false,
    };
    let shift_tab = KeystrokeInput {
        shift: true,
        ..plain("tab")
    };

    // #149: Tab with an active selection on non-list or multi-line text indents lines instead of overwriting.
    assert_eq!(
        evaluate_markdown_keystroke("hello world", 0..5, 5, 0, &plain("tab")),
        KeystrokeDecision::SourceEdit {
            edit_range: 0..0,
            replacement: "  ".to_string(),
            post_selection: Some(2..7),
        }
    );
    assert_eq!(
        evaluate_markdown_keystroke("line one\nline two", 2..14, 14, 2, &plain("tab")),
        KeystrokeDecision::SourceEdit {
            edit_range: 0..17,
            replacement: "  line one\n  line two".to_string(),
            post_selection: Some(4..18),
        }
    );
    assert_eq!(
        evaluate_markdown_keystroke("  line one\n  line two", 4..18, 18, 4, &shift_tab),
        KeystrokeDecision::SourceEdit {
            edit_range: 0..21,
            replacement: "line one\nline two".to_string(),
            post_selection: Some(2..14),
        }
    );

    // #150: surrounding_code_span_delimiters must not false-match prose between separate code spans or mismatched ticks.
    assert_eq!(surrounding_code_span_delimiters("`a` x `b`", &(4..5)), None);
    assert_eq!(surrounding_code_span_delimiters("``a`", &(2..3)), None);
    let padded = "`` `x` ``";
    let (open, close) = surrounding_code_span_delimiters(padded, &(3..6)).unwrap();
    assert_eq!(&padded[open], "``");
    assert_eq!(&padded[close], "``");
}

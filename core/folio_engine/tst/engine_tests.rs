use folio_engine::mermaid::postprocess_mermaid_svg;
use folio_engine::{
    analyze_markdown_document, analyze_markdown_document_with_options,
    compute_newline_continuation, extract_xml_attr, layout_latex, normalize_svg_markup,
    plain_text_summary, render_mermaid_to_svg, replace_code_fence_language, DocumentStats,
    HtmlInlineTagKind, MarkdownBlockDecorationKind, NewlineAction, SyntaxTokenKind, ThemeId,
    ThemeMetrics,
};

#[test]
fn test_document_stats() {
    let text = "Hello world from Folio.\nSecond line here.";
    let stats = DocumentStats::compute(text, Some((0, 11)));
    assert_eq!(stats.words, 7);
    assert_eq!(stats.lines, 2);
    assert_eq!(stats.selected_words, 2);
    assert_eq!(stats.selected_characters, 11);
}

#[test]
fn test_latex_parser_and_layout() {
    let latex = r"\nabla \cdot \mathbf{E} = \frac{\rho}{\varepsilon_0}";
    let plan = layout_latex(latex, 18.0, true);
    assert!(plan.width > 60.0);
    assert!(plan.ascent > 12.0);
    assert!(plan.descent > 6.0);
    assert!(!plan.primitives.is_empty());

    let summary = plain_text_summary(latex);
    assert!(summary.contains('∇'));
    assert!(summary.contains('ρ'));
}

#[test]
fn test_markdown_analysis_and_newline() {
    let sample = "# Main Title\nSome **bold** and `code` and $\\alpha + \\beta$.\n\n$$\n\\int_0^1 x^2 dx\n$$\n";
    let analysis = analyze_markdown_document(sample, 0, false, false);
    assert_eq!(analysis.headings.len(), 1);
    assert_eq!(analysis.headings[0].title, "Main Title");
    assert!(analysis.syntax_fold_spans.iter().any(|s| s.is_revealed));
    assert!(analysis.syntax_fold_spans.iter().any(|s| !s.is_revealed));
    assert!(analysis
        .block_decorations
        .iter()
        .any(|b| matches!(b.kind, MarkdownBlockDecorationKind::InlineCode)));

    assert_eq!(
        compute_newline_continuation("- [x] Finish engine"),
        NewlineAction::InsertPrefix("- [ ] ".to_string())
    );
    assert_eq!(
        compute_newline_continuation("- [ ]   "),
        NewlineAction::ClearEmptyListLine
    );
    assert_eq!(
        compute_newline_continuation("  1. First item"),
        NewlineAction::InsertPrefix("  2. ".to_string())
    );
}

#[test]
fn test_replace_code_fence_language_and_table_headers() {
    let md =
        "Intro\n```swift\nlet x = 1\n```\n| Col A | Col B |\n| :--- | :--- |\n| `v1` | `v2` |\n";
    let fence_offset = md.find("```swift").unwrap();
    let updated = replace_code_fence_language(md, fence_offset, "rust").unwrap();
    assert!(updated.contains("```rust\nlet x = 1\n```"));

    let cleared = replace_code_fence_language(&updated, fence_offset, "").unwrap();
    assert!(cleared.contains("```\nlet x = 1\n```"));

    let analysis = analyze_markdown_document(md, 0, false, false);
    let table_rows: Vec<_> = analysis
        .block_decorations
        .iter()
        .filter_map(|b| match &b.kind {
            MarkdownBlockDecorationKind::TableRow {
                is_header,
                is_separator,
                columns,
            } => Some((*is_header, *is_separator, columns.clone())),
            _ => None,
        })
        .collect();
    assert_eq!(table_rows.len(), 3);
    assert!(table_rows[0].0); // Header row
    assert!(table_rows[1].1); // Separator row
    assert!(!table_rows[2].0); // Body row
    assert!(!table_rows[2].1);
}

#[test]
fn test_all_five_themes_light_and_dark_variants() {
    let mut dark_bgs = Vec::new();
    for &theme in ThemeId::all() {
        let light = ThemeMetrics::for_theme(theme, false);
        let dark = ThemeMetrics::for_theme(theme, true);
        assert!(!light.is_dark);
        assert!(dark.is_dark);
        assert!(light.base_font_size > 12.0);
        assert!(light.max_write_width > 600.0);
        assert_eq!(light.base_font_size, dark.base_font_size);
        assert_eq!(light.max_write_width, dark.max_write_width);
        assert_ne!(light.editor_bg, dark.editor_bg);
        assert_ne!(light.text_fg, dark.text_fg);
        dark_bgs.push(dark.editor_bg);
    }
    for i in 0..dark_bgs.len() {
        for j in (i + 1)..dark_bgs.len() {
            assert_ne!(dark_bgs[i], dark_bgs[j]);
        }
    }
}

#[test]
fn test_flowchart_mermaid_to_svg() {
    let src = "flowchart TD\n    A[Start] --> B{Decision}\n    B -->|Yes| C((Done))\n";
    let res = render_mermaid_to_svg(src, false);
    assert!(res.svg.starts_with("<svg"));
    assert!(res.svg.contains("Start"));
    assert!(res.svg.contains("Decision"));
    assert!(res.svg.contains("Done"));
    assert!(res.width > 100.0);
    assert!(res.height > 100.0);
}

#[test]
fn test_sequence_diagram_to_svg() {
    let src = "sequenceDiagram\n    Alice->>Bob: Hello Bob\n    Bob-->>Alice: Hi Alice\n";
    let res = render_mermaid_to_svg(src, true);
    assert!(res.svg.contains("Alice"));
    assert!(res.svg.contains("Bob"));
    assert!(res.svg.contains("Hello Bob"));
    assert!(!res.svg.contains(r#"dy="1em""#));
}

#[test]
fn test_pie_and_state_and_class_diagrams() {
    let pie = "pie title Pets\n    \"Dogs\" : 60\n    \"Cats\" : 40\n";
    let pie_svg = render_mermaid_to_svg(pie, false);
    assert!(pie_svg.svg.contains("Pets"));
    assert!(pie_svg.svg.contains("Dogs"));

    let state = "stateDiagram-v2\n    [*] --> Idle\n    Idle --> Running : start\n";
    let state_svg = render_mermaid_to_svg(state, false);
    assert!(state_svg.svg.contains("Idle"));
    assert!(state_svg.svg.contains("Running"));

    let class = "classDiagram\n    Animal <|-- Duck\n    class Duck {\n        +swim()\n    }\n";
    let class_svg = render_mermaid_to_svg(class, false);
    assert!(class_svg.svg.contains("Animal"));
    assert!(class_svg.svg.contains("Duck"));
}

#[test]
fn test_normalize_svg_markup() {
    let raw = "<svg viewBox=\"0 0 320 180\"><circle cx=\"50\" cy=\"50\" r=\"40\"/></svg>";
    let (svg, width, height) = normalize_svg_markup(raw).unwrap();
    assert!((width - 320.0).abs() < f32::EPSILON);
    assert!((height - 180.0).abs() < f32::EPSILON);
    assert!(svg.contains("xmlns="));
}

#[test]
fn test_flowchart_ampersand_in_quoted_label_and_cyclic_state_diagram() {
    let flow = "flowchart LR\n    A[\"R&D & QA\"] --> B[\"Ship &lt;v1&gt;\"]\n";
    let flow_svg = render_mermaid_to_svg(flow, false);
    assert!(flow_svg.svg.contains("R&amp;D &amp; QA"));
    assert!(flow_svg.svg.contains("Ship &lt;v1&gt;"));

    let styler_flow = "flowchart LR\n    Styler[\"Live Buffer Folds & Inlays\"] --> View[\"HybridMarkdownTextView\"]\n";
    let styler_svg = render_mermaid_to_svg(styler_flow, false);
    assert!(
        styler_svg.svg.contains("Live Buffer Folds &amp; Inlays"),
        "SVG was: {}",
        styler_svg.svg
    );

    let cyclic_state =
        "stateDiagram-v2\n    Idle --> Running : start\n    Running --> Idle : stop\n";
    let state_svg = render_mermaid_to_svg(cyclic_state, false);
    assert!(state_svg.svg.contains("Idle"));
    assert!(state_svg.svg.contains("Running"));
}

#[test]
fn test_rich_media_images_mermaid_svg_and_inline_html() {
    let doc = "# Rich Media\n\
        ![Diagram](https://example.com/diagram.png \"Arch\")\n\
        <img src=\"assets/logo.svg\" alt=\"Logo\" width=\"240\" height=\"80\" />\n\
        Press <kbd>Cmd+P</kbd> for <mark>highlight</mark>, H<sub>2</sub>O, x<sup>2</sup>, and <u>underline</u>.\n\
        ```mermaid\n\
        flowchart LR\n\
            A[Source] --> B[Rendered SVG]\n\
        ```\n\
        <svg viewBox=\"0 0 200 80\"><rect width=\"200\" height=\"80\" rx=\"8\"/></svg>\n";

    let analysis = analyze_markdown_document_with_options(doc, 0, false, false, true, false);
    assert!(analysis.block_decorations.iter().any(|b| matches!(
        &b.kind,
        MarkdownBlockDecorationKind::Image { alt, url, is_html: false, .. }
            if alt == "Diagram" && url == "https://example.com/diagram.png"
    )));
    assert!(analysis.block_decorations.iter().any(|b| matches!(
        &b.kind,
        MarkdownBlockDecorationKind::Image { alt, url, width: Some(240), height: Some(80), is_html: true, .. }
            if alt == "Logo" && url == "assets/logo.svg"
    )));
    assert!(analysis.block_decorations.iter().any(|b| matches!(
        &b.kind,
        MarkdownBlockDecorationKind::MermaidBlock { svg, .. } if svg.starts_with("<svg")
    )));
    assert!(analysis.block_decorations.iter().any(|b| matches!(
        &b.kind,
        MarkdownBlockDecorationKind::SvgBlock { width, height, .. }
            if (*width - 200.0).abs() < 0.1 && (*height - 80.0).abs() < 0.1
    )));
    assert!(analysis.block_decorations.iter().any(|b| matches!(
        &b.kind,
        MarkdownBlockDecorationKind::HtmlInline {
            tag: HtmlInlineTagKind::Kbd,
            ..
        }
    )));
    assert!(analysis
        .syntax_fold_spans
        .iter()
        .any(|s| s.kind == SyntaxTokenKind::HtmlTag && !s.is_revealed));

    let raw_analysis = analyze_markdown_document_with_options(doc, 999, false, false, false, false);
    assert!(raw_analysis.syntax_fold_spans.iter().all(|s| s.is_revealed));
}

#[test]
fn test_svg_normalizer_closing_before_opening_and_stroke_width_collision() {
    let (_, width, height) =
        normalize_svg_markup("</svg><svg viewBox=\"0 0 100 50\"><rect/></svg>").unwrap();
    assert!((width - 100.0).abs() < f32::EPSILON);
    assert!((height - 50.0).abs() < f32::EPSILON);
    assert!(normalize_svg_markup("</svg><svg>").is_none());

    let (wide_svg, wide_w, wide_h) = normalize_svg_markup(
        "<svg stroke-width=\"1.5\" width=\"400\" height=\"220\"><rect width=\"400\" height=\"220\"/></svg>",
    )
    .unwrap();
    assert!((wide_w - 400.0).abs() < f32::EPSILON);
    assert!((wide_h - 220.0).abs() < f32::EPSILON);
    assert!(wide_svg.contains("stroke-width=\"1.5\""));

    let (styled_svg, _, _) = postprocess_mermaid_svg(
        "<svg viewBox=\"0 0 120 60\"><!-- </style> --><style>svg{fill:red;}</style><rect/></svg>",
        false,
    )
    .unwrap();
    assert!(styled_svg.contains("<style>svg {"));

    let tag = "<img alt=\"width=10\" data-stroke-width=\"2\" width=\"320\" height=\"160\" src=\"diagram.svg\" />";
    assert_eq!(extract_xml_attr(tag, "width"), Some("320"));
    assert_eq!(extract_xml_attr(tag, "height"), Some("160"));
}

#[test]
fn test_svg_markers_scientific_notation_and_stateful_path_commands() {
    let sci_raw = "<svg viewBox=\"0 0 100 100\"><path d=\"M 10 10 l 6.123e-17 40\" marker-end=\"url(#my-svg_flowchart-v2-pointEnd)\"/></svg>";
    let (sci_svg, _, _) = postprocess_mermaid_svg(sci_raw, false).unwrap();
    assert!(
        sci_svg.contains("translate(10.00,50.00) rotate(90.00)"),
        "Expected vertical 90 deg marker tangent for scientific notation delta, got: {sci_svg}"
    );

    let hv_raw = "<svg viewBox=\"0 0 100 100\"><path d=\"M 10 10 H 60 V 50\" marker-start=\"url(#my-svg_flowchart-v2-pointStart)\" marker-end=\"url(#my-svg_flowchart-v2-pointEnd)\"/></svg>";
    let (hv_svg, _, _) = postprocess_mermaid_svg(hv_raw, false).unwrap();
    assert!(
        hv_svg.contains("translate(10.00,10.00) rotate(180.00)"),
        "Expected 180 deg outward start marker for rightward H command, got: {hv_svg}"
    );
    assert!(
        hv_svg.contains("translate(60.00,50.00) rotate(90.00)"),
        "Expected 90 deg end tangent for downward V command, got: {hv_svg}"
    );

    let arc_raw = "<svg viewBox=\"0 0 100 100\"><path d=\"M 10 50 A 20 20 0 0 1 50 50\" marker-start=\"url(#my-svg_flowchart-v2-pointStart)\" marker-end=\"url(#my-svg_flowchart-v2-pointEnd)\"/></svg>";
    let (arc_svg, _, _) = postprocess_mermaid_svg(arc_raw, false).unwrap();
    assert!(
        arc_svg.contains("translate(10.00,50.00) rotate(90.00)"),
        "Expected 90 deg outward start marker for upward (-90 deg) semicircular arc, got: {arc_svg}"
    );
    assert!(
        arc_svg.contains("translate(50.00,50.00) rotate(90.00)"),
        "Expected 90 deg end tangent on semicircular SVG arc, got: {arc_svg}"
    );
}

#[test]
fn test_document_stats_utf8_and_utf16_streaming_parity() {
    let text = "café 🦀 naïve\nsecond line";
    let crab_byte = text.find('🦀').unwrap();
    let naive_end_byte = text.find('\n').unwrap();
    // "café " = 5 UTF-16 units; "🦀 naïve" = 2 + 1 + 5 = 8 UTF-16 units.
    let s_u16 = DocumentStats::compute(text, Some((5, 8)));
    let s_u8 = DocumentStats::compute_utf8(text, Some(crab_byte..naive_end_byte));
    assert_eq!(s_u16, s_u8);
    assert_eq!(s_u8.words, 4);
    assert_eq!(s_u8.lines, 2);
    assert_eq!(s_u8.selected_characters, 8);
    assert_eq!(s_u8.selected_words, 1);
}

#[test]
fn test_ffi_catch_unwind_recovers_literal_formatted_and_opaque_panics() {
    use folio_engine::ffi::{
        ffi_catch_unwind, ot_engine_free_cursor_edit, ot_engine_free_latex_line_classification,
        ot_engine_free_macro_template_analysis, ot_engine_free_newline_action,
        ot_engine_free_normalized_display_math, ot_engine_free_paragraph_reflow,
        ot_engine_free_span_edit, OTCursorEditResult, OTLatexLineClassification,
        OTMacroTemplateAnalysis, OTNewlineAction, OTNormalizedDisplayMath, OTParagraphReflow,
        OTSpanEditResult,
    };
    use std::ptr;

    assert_eq!(ffi_catch_unwind(0_usize, || 99_usize), 99_usize);

    let literal_fallback: *mut u8 = ffi_catch_unwind(ptr::null_mut(), || {
        panic!("deliberate literal panic across FFI guard");
    });
    assert!(literal_fallback.is_null());

    let formatted_code = 42_u32;
    let formatted_fallback = ffi_catch_unwind(-1_i32, || {
        panic!("deliberate formatted panic {formatted_code}");
    });
    assert_eq!(formatted_fallback, -1);

    let opaque_fallback = ffi_catch_unwind(7_u64, || {
        std::panic::panic_any(1337_u32);
    });
    assert_eq!(opaque_fallback, 7);

    let span_fallback = ffi_catch_unwind(
        OTSpanEditResult {
            replacement: ptr::null_mut(),
            replace_loc: 0,
            replace_len: 0,
            select_loc: 0,
            select_len: 0,
        },
        || panic!("span edit panic {}", 1),
    );
    assert!(span_fallback.replacement.is_null());

    unsafe {
        ot_engine_free_span_edit(span_fallback);
        ot_engine_free_cursor_edit(OTCursorEditResult {
            text: ptr::null_mut(),
            cursor_byte: 0,
        });
        ot_engine_free_newline_action(OTNewlineAction {
            kind: 0,
            prefix: ptr::null_mut(),
        });
        ot_engine_free_paragraph_reflow(OTParagraphReflow {
            found: false,
            start_line: 0,
            end_line: 0,
            replacement: ptr::null_mut(),
        });
        ot_engine_free_latex_line_classification(OTLatexLineClassification {
            kind: 0,
            has_opt_arg: false,
            open_loc: 0,
            open_len: 0,
            opt_loc: 0,
            opt_len: 0,
            space_loc: 0,
            space_len: 0,
            body_loc: 0,
            body_len: 0,
            close_loc: 0,
            close_len: 0,
            cmd: ptr::null_mut(),
            opt_arg: ptr::null_mut(),
            arg1: ptr::null_mut(),
        });
        ot_engine_free_macro_template_analysis(OTMacroTemplateAnalysis {
            shows_body: true,
            heading_level: 0,
            color_name: ptr::null_mut(),
            prefix_label: ptr::null_mut(),
            vspace_args: ptr::null_mut(),
        });
        ot_engine_free_normalized_display_math(OTNormalizedDisplayMath {
            cleaned_latex: ptr::null_mut(),
            explicit_tag: ptr::null_mut(),
        });
    }
}

#[test]
fn test_ffi_null_pointers_and_free_functions_handle_fallbacks() {
    use folio_engine::ffi::{
        ot_engine_analyze_macro_template, ot_engine_apply_newline_at_cursor,
        ot_engine_classify_latex_line, ot_engine_compute_stats, ot_engine_edit_newline_utf16,
        ot_engine_free_bibtex, ot_engine_free_cursor_edit, ot_engine_free_latex_directives,
        ot_engine_free_latex_inlines, ot_engine_free_latex_line_classification,
        ot_engine_free_macro_template_analysis, ot_engine_free_math_layout,
        ot_engine_free_mermaid_result, ot_engine_free_newline_action,
        ot_engine_free_normalized_display_math, ot_engine_free_paragraph_reflow,
        ot_engine_free_span_edit, ot_engine_free_string, ot_engine_language_accent_color,
        ot_engine_layout_latex, ot_engine_newline_continuation, ot_engine_normalize_display_math,
        ot_engine_normalize_svg, ot_engine_parse_bibtex, ot_engine_plain_text_latex,
        ot_engine_reflow_markdown, ot_engine_reflow_paragraph_at_line,
        ot_engine_render_markdown_html, ot_engine_render_mermaid_svg,
        ot_engine_scan_latex_directives, ot_engine_scan_latex_inlines, ot_engine_theme_metrics,
    };
    use std::ptr;

    let metrics = ot_engine_theme_metrics(999, true);
    assert!(metrics.is_dark);
    assert!(metrics.base_font_size > 0.0);

    unsafe {
        let stats = ot_engine_compute_stats(ptr::null(), true, 10, 20);
        assert_eq!(stats.words, 0);
        assert_eq!(stats.lines, 1);

        let accent = ot_engine_language_accent_color(ptr::null(), false);
        assert!(accent.a > 0.0);

        let mermaid = ot_engine_render_mermaid_svg(ptr::null(), false);
        assert!(!mermaid.is_null());
        ot_engine_free_mermaid_result(mermaid);
        ot_engine_free_mermaid_result(ptr::null_mut());

        assert!(ot_engine_normalize_svg(ptr::null()).is_null());

        let html = ot_engine_render_markdown_html(ptr::null(), ptr::null());
        ot_engine_free_string(html);
        ot_engine_free_string(ptr::null_mut());

        let math = ot_engine_layout_latex(ptr::null(), 16.0, true);
        ot_engine_free_math_layout(math);
        ot_engine_free_math_layout(ptr::null_mut());

        ot_engine_free_string(ot_engine_plain_text_latex(ptr::null()));
        ot_engine_free_newline_action(ot_engine_newline_continuation(ptr::null()));
        ot_engine_free_cursor_edit(ot_engine_apply_newline_at_cursor(ptr::null(), 0));
        ot_engine_free_span_edit(ot_engine_edit_newline_utf16(ptr::null(), 0, 0));
        ot_engine_free_paragraph_reflow(ot_engine_reflow_paragraph_at_line(ptr::null(), 1, 80));
        ot_engine_free_string(ot_engine_reflow_markdown(ptr::null(), 80));

        let inlines = ot_engine_scan_latex_inlines(ptr::null());
        ot_engine_free_latex_inlines(inlines);
        ot_engine_free_latex_inlines(ptr::null_mut());

        let directives = ot_engine_scan_latex_directives(ptr::null(), true);
        ot_engine_free_latex_directives(directives);
        ot_engine_free_latex_directives(ptr::null_mut());

        ot_engine_free_latex_line_classification(ot_engine_classify_latex_line(ptr::null()));
        ot_engine_free_macro_template_analysis(ot_engine_analyze_macro_template(
            ptr::null(),
            ptr::null(),
        ));
        ot_engine_free_normalized_display_math(ot_engine_normalize_display_math(
            ptr::null(),
            ptr::null(),
        ));

        let bib = ot_engine_parse_bibtex(ptr::null());
        ot_engine_free_bibtex(bib);
        ot_engine_free_bibtex(ptr::null_mut());
    }
}

#[test]
fn test_ffi_markdown_syntax_null_and_invalid_utf8() {
    use folio_engine::ffi::{
        ot_engine_free_markdown_syntax, ot_engine_has_markdown_block_context_syntax,
        ot_engine_markdown_matches_outside_regions, ot_engine_parse_markdown_syntax,
    };
    use std::os::raw::c_char;
    use std::ptr;

    let invalid_utf8: &[u8] = b"\xff\xfehello\x80world\0";
    let bad_ptr = invalid_utf8.as_ptr().cast::<c_char>();

    unsafe {
        let syntax = ot_engine_parse_markdown_syntax(ptr::null(), false, 4096);
        assert!(!syntax.is_null());
        assert!(!ot_engine_markdown_matches_outside_regions(
            ptr::null(),
            syntax,
            ptr::null(),
            0,
            0,
            0,
            0,
            0,
        ));
        assert!(!ot_engine_markdown_matches_outside_regions(
            syntax,
            ptr::null(),
            ptr::null(),
            0,
            0,
            0,
            0,
            0,
        ));
        assert!(!ot_engine_markdown_matches_outside_regions(
            syntax,
            syntax,
            ptr::null(),
            2,
            0,
            0,
            0,
            0,
        ));
        assert!(ot_engine_markdown_matches_outside_regions(
            syntax,
            syntax,
            ptr::null(),
            0,
            0,
            0,
            0,
            0,
        ));
        ot_engine_free_markdown_syntax(syntax);
        ot_engine_free_markdown_syntax(ptr::null_mut());

        assert!(!ot_engine_has_markdown_block_context_syntax(
            ptr::null(),
            true
        ));
        assert!(!ot_engine_has_markdown_block_context_syntax(bad_ptr, true));
        assert!(!ot_engine_has_markdown_block_context_syntax(bad_ptr, false));
        ot_engine_free_markdown_syntax(ot_engine_parse_markdown_syntax(bad_ptr, false, 4096));
        ot_engine_free_markdown_syntax(ot_engine_parse_markdown_syntax(bad_ptr, true, 0));
    }
}

#[test]
fn test_ffi_markdown_syntax_oob_regions_and_corrupt_slices() {
    use folio_engine::ffi::{
        ot_engine_free_markdown_syntax, ot_engine_markdown_matches_outside_regions,
        ot_engine_parse_markdown_syntax, OTMarkdownLineRegion, OTStringSlice,
    };
    use std::ffi::CString;
    use std::ptr;

    let doc = CString::new("🦀 café\n- [ ] 🚀 task\n\n| a | b |\n|---|---|\n| 🦀 | 🚀 |").unwrap();

    unsafe {
        let syn_zero = ot_engine_parse_markdown_syntax(doc.as_ptr(), false, 0);
        let syn_max = ot_engine_parse_markdown_syntax(doc.as_ptr(), true, u32::MAX);
        let oob_regions = [
            OTMarkdownLineRegion {
                old_start_line: 0,
                old_end_line: 0,
                new_start_line: u32::MAX,
                new_end_line: u32::MAX,
            },
            OTMarkdownLineRegion {
                old_start_line: u32::MAX,
                old_end_line: u32::MAX,
                new_start_line: 0,
                new_end_line: u32::MAX,
            },
        ];
        let _ = ot_engine_markdown_matches_outside_regions(
            syn_zero,
            syn_max,
            oob_regions.as_ptr(),
            oob_regions.len(),
            i32::MIN,
            i32::MIN,
            0,
            0,
        );
        let _ = ot_engine_markdown_matches_outside_regions(
            syn_max,
            syn_max,
            oob_regions.as_ptr(),
            oob_regions.len(),
            i32::MAX,
            i32::MAX,
            u32::MAX,
            u32::MAX,
        );

        let syn_mut = ot_engine_parse_markdown_syntax(doc.as_ptr(), false, 4096);
        assert!(!syn_mut.is_null());
        if (*syn_mut).block_count > 0 && !(*syn_mut).blocks.is_null() {
            let first_blk = &mut *(*syn_mut).blocks;
            first_blk.child_first = u32::MAX;
            first_blk.child_count = u32::MAX;
            first_blk.primary_text = OTStringSlice {
                offset: u32::MAX,
                len: u32::MAX,
            };
        }
        assert!(!ot_engine_markdown_matches_outside_regions(
            syn_mut,
            syn_max,
            ptr::null(),
            0,
            0,
            0,
            0,
            0,
        ));

        ot_engine_free_markdown_syntax(syn_mut);
        ot_engine_free_markdown_syntax(syn_zero);
        ot_engine_free_markdown_syntax(syn_max);
    }
}

#[test]
fn test_ffi_out_of_bounds_offsets_on_unicode_edits() {
    use folio_engine::ffi::{
        ot_engine_apply_newline_at_cursor, ot_engine_compute_stats,
        ot_engine_edit_heading_level_utf16, ot_engine_edit_heading_level_utf8,
        ot_engine_edit_newline_utf16, ot_engine_edit_newline_utf8,
        ot_engine_edit_symmetric_delimiter_utf16, ot_engine_edit_symmetric_delimiter_utf8,
        ot_engine_edit_task_checkbox_utf16, ot_engine_edit_task_checkbox_utf8,
        ot_engine_free_cursor_edit, ot_engine_free_paragraph_reflow, ot_engine_free_span_edit,
        ot_engine_reflow_paragraph_at_line, ot_engine_set_heading_level_at_cursor,
        ot_engine_toggle_symmetric_delimiter, ot_engine_toggle_task_checkbox_at_cursor,
    };
    use std::ffi::CString;

    let doc = CString::new("🦀 café\n- [ ] 🚀 task").unwrap();
    let delim = CString::new("**").unwrap();
    let doc_ptr = doc.as_ptr();
    let delim_ptr = delim.as_ptr();

    unsafe {
        let stats_oob = ot_engine_compute_stats(doc_ptr, true, usize::MAX, usize::MAX);
        assert_eq!(stats_oob.selected_words, 0);
        assert_eq!(stats_oob.selected_characters, 0);

        let stats_mid_surrogate = ot_engine_compute_stats(doc_ptr, true, 1, 2);
        assert_eq!(stats_mid_surrogate.words, 2);
        assert_eq!(stats_mid_surrogate.selected_words, 0);

        for bad_offset in [1_usize, 2, 3, 7, 999, usize::MAX] {
            ot_engine_free_cursor_edit(ot_engine_apply_newline_at_cursor(doc_ptr, bad_offset));
            ot_engine_free_cursor_edit(ot_engine_toggle_symmetric_delimiter(
                doc_ptr, bad_offset, delim_ptr,
            ));
            ot_engine_free_cursor_edit(ot_engine_set_heading_level_at_cursor(
                doc_ptr, bad_offset, 99,
            ));
            ot_engine_free_cursor_edit(ot_engine_toggle_task_checkbox_at_cursor(
                doc_ptr, bad_offset,
            ));

            ot_engine_free_span_edit(ot_engine_edit_newline_utf8(doc_ptr, bad_offset, usize::MAX));
            ot_engine_free_span_edit(ot_engine_edit_symmetric_delimiter_utf8(
                doc_ptr, bad_offset, 3, delim_ptr,
            ));
            ot_engine_free_span_edit(ot_engine_edit_heading_level_utf8(
                doc_ptr,
                bad_offset,
                usize::MAX,
                250,
                true,
            ));
            ot_engine_free_span_edit(ot_engine_edit_task_checkbox_utf8(
                doc_ptr,
                bad_offset,
                usize::MAX,
            ));

            ot_engine_free_span_edit(ot_engine_edit_newline_utf16(
                doc_ptr,
                bad_offset,
                usize::MAX,
            ));
            ot_engine_free_span_edit(ot_engine_edit_symmetric_delimiter_utf16(
                doc_ptr, bad_offset, 1, delim_ptr,
            ));
            ot_engine_free_span_edit(ot_engine_edit_heading_level_utf16(
                doc_ptr,
                bad_offset,
                usize::MAX,
                0,
                false,
            ));
            ot_engine_free_span_edit(ot_engine_edit_task_checkbox_utf16(
                doc_ptr,
                bad_offset,
                usize::MAX,
            ));
        }

        let reflow_oob = ot_engine_reflow_paragraph_at_line(doc_ptr, u32::MAX, 0);
        assert!(!reflow_oob.found);
        ot_engine_free_paragraph_reflow(reflow_oob);
    }
}

#[test]
fn test_ffi_malformed_invalid_utf8_inputs_do_not_panic_or_leak() {
    use folio_engine::ffi::{
        ot_engine_analyze_macro_template, ot_engine_classify_latex_line, ot_engine_compute_stats,
        ot_engine_edit_symmetric_delimiter_utf16, ot_engine_free_bibtex,
        ot_engine_free_latex_directives, ot_engine_free_latex_inlines,
        ot_engine_free_latex_line_classification, ot_engine_free_macro_template_analysis,
        ot_engine_free_math_layout, ot_engine_free_mermaid_result, ot_engine_free_newline_action,
        ot_engine_free_normalized_display_math, ot_engine_free_span_edit, ot_engine_free_string,
        ot_engine_language_accent_color, ot_engine_layout_latex, ot_engine_newline_continuation,
        ot_engine_normalize_display_math, ot_engine_normalize_svg, ot_engine_parse_bibtex,
        ot_engine_plain_text_latex, ot_engine_reflow_markdown, ot_engine_render_markdown_html,
        ot_engine_render_mermaid_svg, ot_engine_scan_latex_directives,
        ot_engine_scan_latex_inlines,
    };
    use std::os::raw::c_char;

    let invalid_utf8: &[u8] = b"\xff\xfehello\x80world\0";
    let bad_ptr = invalid_utf8.as_ptr().cast::<c_char>();

    unsafe {
        let stats = ot_engine_compute_stats(bad_ptr, true, 0, 5);
        assert!(stats.lines >= 1);
        let _ = ot_engine_language_accent_color(bad_ptr, true);

        ot_engine_free_mermaid_result(ot_engine_render_mermaid_svg(bad_ptr, true));
        ot_engine_free_mermaid_result(ot_engine_normalize_svg(bad_ptr));
        ot_engine_free_string(ot_engine_render_markdown_html(bad_ptr, bad_ptr));
        ot_engine_free_math_layout(ot_engine_layout_latex(bad_ptr, -12.0, false));
        ot_engine_free_string(ot_engine_plain_text_latex(bad_ptr));
        ot_engine_free_newline_action(ot_engine_newline_continuation(bad_ptr));
        ot_engine_free_span_edit(ot_engine_edit_symmetric_delimiter_utf16(
            bad_ptr, 0, 5, bad_ptr,
        ));
        ot_engine_free_string(ot_engine_reflow_markdown(bad_ptr, 0));

        ot_engine_free_latex_inlines(ot_engine_scan_latex_inlines(bad_ptr));
        ot_engine_free_latex_directives(ot_engine_scan_latex_directives(bad_ptr, true));
        ot_engine_free_latex_line_classification(ot_engine_classify_latex_line(bad_ptr));
        ot_engine_free_macro_template_analysis(ot_engine_analyze_macro_template(bad_ptr, bad_ptr));
        ot_engine_free_normalized_display_math(ot_engine_normalize_display_math(bad_ptr, bad_ptr));
        ot_engine_free_bibtex(ot_engine_parse_bibtex(bad_ptr));
    }
}

#[test]
fn test_newline_emoji_bullets_crlf_tasks_and_mid_surrogate_stats() {
    use folio_engine::markdown::{
        apply_newline_at_cursor, edit_toggle_task_checkbox, replace_code_fence_language,
    };

    for bullet in ["- 😀", "- 🦀", "- a😀", "- [😀", "- éé"] {
        let (out, cursor) = apply_newline_at_cursor(bullet, bullet.len());
        assert_eq!(out, format!("{bullet}\n- "));
        assert_eq!(cursor, out.len());
    }

    let crlf_task = "- [ ]\r\nnext";
    let (toggled, _) = edit_toggle_task_checkbox(crlf_task, 2..2).apply(crlf_task);
    assert_eq!(toggled, "- [x]\r\nnext");

    assert_eq!(replace_code_fence_language("😀```rs\n", 1, "py"), None);

    let stats = DocumentStats::compute("😀 hello", Some((1, 4)));
    assert_eq!(stats.selected_characters, 4);
    assert!(stats.selected_words >= 1);
}

#[test]
fn test_editing_svg_reflow_and_stats_regression_fixes() {
    use folio_engine::markdown::{apply_newline_at_cursor, edit_toggle_task_checkbox};
    use folio_engine::mermaid::normalize_svg_markup;
    use folio_engine::reflow::reflow_markdown;

    // #141: Enter after '- ' when trailing text exists must not delete trailing text
    let (nl_out, _) = apply_newline_at_cursor("- trailing", 2);
    assert_eq!(nl_out, "- \ntrailing");

    // #164: edit_toggle_task_checkbox must not match prose '[ ] ' and must handle tab after box
    let prose = "check [ ] in prose";
    let (prose_out, _) = edit_toggle_task_checkbox(prose, 0..0).apply(prose);
    assert_eq!(prose_out, prose);

    let tab_task = "- [ ]\tTask";
    let (tab_out, _) = edit_toggle_task_checkbox(tab_task, 0..0).apply(tab_task);
    assert_eq!(tab_out, "- [x]\tTask");

    // #168: consumed closing emphasis delimiter is not reused across plain prose
    let wrapped = reflow_markdown("*a* b *c d*", 5);
    assert_eq!(wrapped, "*a* b\n*c d*");

    // #191 & #192: self-closing <svg .../> and quoted '>' in attributes
    let (norm_svg, _, _) =
        normalize_svg_markup(r#"<svg data-gt="a>b" viewBox="0 0 40 30" width="100%"/>"#)
            .expect("self-closing svg");
    assert!(norm_svg.ends_with("/>"));
    assert!(norm_svg.contains(r#"width="40""#));
    assert!(norm_svg.contains(r#"data-gt="a>b""#));

    // #193: CRLF paragraph without trailing newline must not gain stray \r at EOF
    let crlf_no_eof = "one two three\r\nfour five";
    let reflowed = reflow_markdown(crlf_no_eof, 40);
    assert!(!reflowed.ends_with('\r'), "got {reflowed:?}");

    // #194: characters_without_spaces matches UTF-16 unit of characters
    let emoji_stats = DocumentStats::compute("😀 a", None);
    assert_eq!(emoji_stats.characters, 4);
    assert_eq!(emoji_stats.characters_without_spaces, 3);
}

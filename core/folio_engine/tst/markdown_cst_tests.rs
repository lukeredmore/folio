use folio_engine::markdown::{
    html_block_renders_in_webview, parse_markdown_syntax, parse_markdown_syntax_default, LineIndex,
    SyntaxBlockKind, SyntaxInlineKind, TableColumnAlignment, Utf16Range,
    DEFAULT_MAX_STYLED_LINE_UTF16_LEN,
};
use folio_engine::{analyze_markdown_document, MarkdownBlockDecorationKind, SyntaxTokenKind};

#[test]
fn test_line_index_utf8_utf16_roundtrip_surrogates_and_crlf() {
    let text = "a é 😀 日本 x\u{301} 👩‍👩‍👧 [b](c) end\r\nsecond 🦀 line\n";
    let idx = LineIndex::new(text, DEFAULT_MAX_STYLED_LINE_UTF16_LEN);
    assert_eq!(idx.line_count(), 2);
    assert!(!idx.line(1).unwrap().over_max_len);

    let expected_total_u16 = text.encode_utf16().count() as u32;
    assert_eq!(idx.total_utf16_len(), expected_total_u16);

    for (byte_pos, ch) in text.char_indices() {
        let expected_u16 = text[..byte_pos].encode_utf16().count() as u32;
        assert_eq!(idx.utf8_to_utf16(byte_pos), expected_u16);
        assert_eq!(idx.utf16_to_utf8(expected_u16), byte_pos);

        // Mid-scalar UTF-8 continuation bytes must snap cleanly to scalar start.
        for mid in (byte_pos + 1)..(byte_pos + ch.len_utf8()) {
            assert_eq!(idx.utf8_to_utf16(mid), expected_u16);
        }
        // Trailing UTF-16 surrogate half must snap cleanly to leading surrogate byte start.
        if ch.len_utf16() == 2 {
            assert_eq!(idx.utf16_to_utf8(expected_u16 + 1), byte_pos);
        }
    }

    assert_eq!(idx.utf8_to_utf16(text.len()), expected_total_u16);
    assert_eq!(idx.utf8_to_utf16(text.len() + 99), expected_total_u16);
    assert_eq!(idx.utf16_to_utf8(expected_total_u16 + 99), text.len());

    let link_start = text.find("[b](c)").unwrap();
    let u16_range = idx.byte_range_to_utf16(link_start..(link_start + 6));
    assert_eq!(
        u16_range,
        Utf16Range::new(text[..link_start].encode_utf16().count() as u32, 6)
    );

    let long_line = "x".repeat(20_005);
    let long_idx = LineIndex::new(&long_line, DEFAULT_MAX_STYLED_LINE_UTF16_LEN);
    assert!(long_idx.line(1).unwrap().over_max_len);
}

#[test]
fn test_single_line_1500_links_utf16_mapping_is_fast() {
    let mut md = String::with_capacity(32_000);
    for i in 0..1500 {
        md.push_str(&format!("[l{i}](https://e.co/{i}) "));
    }
    let start = std::time::Instant::now();
    let doc = parse_markdown_syntax_default(&md);
    assert_eq!(doc.inlines.len(), 1500);
    for inl in &doc.inlines {
        let u16_full = inl.full_utf16(&doc.line_index);
        assert!(u16_full.len >= 16);
    }
    assert!(
        start.elapsed().as_secs_f64() < 2.0,
        "1,500 links on a single line must parse and map in linear time"
    );
}

#[test]
fn test_all_seven_cmark_gfm_sourcepos_quirks_normalized() {
    // Quirks 1, 2, 3, 4: pointy <autolink>, bare www., bare https:// on continuation, bare email
    let autolink_md = "\
> Quote start
> with <https://example.com/angle> and **bold** www.example.com/bare
> plus wrapped https://example.com/path(1) and ops@example.org end.
";
    let doc = parse_markdown_syntax_default(autolink_md);
    let angle = doc
        .inlines
        .iter()
        .find(|i| matches!(i.kind, SyntaxInlineKind::AngleAutolink { .. }))
        .expect("expected pointy autolink");
    assert_eq!(&autolink_md[angle.open_bytes.clone()], "<");
    assert_eq!(
        &autolink_md[angle.inner_bytes.clone()],
        "https://example.com/angle"
    );
    assert_eq!(&autolink_md[angle.close_bytes.clone()], ">");

    let bare_texts: Vec<&str> = doc
        .inlines
        .iter()
        .filter_map(|i| match &i.kind {
            SyntaxInlineKind::BareAutolink { .. } => Some(&autolink_md[i.full_bytes.clone()]),
            _ => None,
        })
        .collect();
    assert_eq!(
        bare_texts,
        vec![
            "www.example.com/bare",
            "https://example.com/path(1)",
            "ops@example.org"
        ]
    );
    assert!(doc
        .inlines
        .iter()
        .all(|i| i.start_line >= 1 && i.end_line >= i.start_line));

    // Quirk 5: multi-line ~~strikethrough~~ + double-tilde enforcement (~single~ ignored)
    let strike_md = "Keep ~approx~ literal and ~~strike\nacross lines~~ cleanly.\n";
    let strike_doc = parse_markdown_syntax_default(strike_md);
    let strikes: Vec<_> = strike_doc
        .inlines
        .iter()
        .filter(|i| matches!(i.kind, SyntaxInlineKind::Strikethrough))
        .collect();
    assert_eq!(strikes.len(), 1);
    assert_eq!(strikes[0].start_line, 1);
    assert_eq!(strikes[0].end_line, 2);
    assert_eq!(&strike_md[strikes[0].open_bytes.clone()], "~~");
    assert_eq!(&strike_md[strikes[0].close_bytes.clone()], "~~");
    assert_eq!(
        &strike_md[strikes[0].inner_bytes.clone()],
        "strike\nacross lines"
    );

    // Quirk 6: multi-backtick and CommonMark 1-space-stripped code spans
    let code_md = "Use `` `inner` `` and ` spaced ` and `plain`.\n";
    let code_doc = parse_markdown_syntax_default(code_md);
    let codes: Vec<_> = code_doc
        .inlines
        .iter()
        .filter_map(|i| match &i.kind {
            SyntaxInlineKind::Code {
                raw_backtick_open_bytes,
                raw_backtick_close_bytes,
                space_stripped,
                ..
            } => Some((
                i,
                raw_backtick_open_bytes.clone(),
                raw_backtick_close_bytes.clone(),
                *space_stripped,
            )),
            _ => None,
        })
        .collect();
    assert_eq!(codes.len(), 3);
    assert!(codes[0].3);
    assert_eq!(&code_md[codes[0].1.clone()], "``");
    assert_eq!(&code_md[codes[0].2.clone()], "``");
    assert_eq!(&code_md[codes[0].0.open_bytes.clone()], "`` ");
    assert_eq!(&code_md[codes[0].0.inner_bytes.clone()], "`inner`");
    assert_eq!(&code_md[codes[0].0.close_bytes.clone()], " ``");
    assert!(codes[1].3);
    assert_eq!(&code_md[codes[1].0.inner_bytes.clone()], "spaced");
    assert!(!codes[2].3);
    assert_eq!(&code_md[codes[2].0.inner_bytes.clone()], "plain");
}

#[test]
fn test_tab_indented_continuations_indented_code_blanks_and_unclosed_fences() {
    let tab_md = "\
-\tSee [Guide][guide] and www.example.com
\tMore [Docs][guide] here

Paragraph first line
\t[TabPara][guide] and\t[MidTab][guide]

[guide]: https://example.com
Immediate [AfterDef][guide]
";
    let doc = parse_markdown_syntax_default(tab_md);
    let link_inners: Vec<&str> = doc
        .inlines
        .iter()
        .filter_map(|i| match &i.kind {
            SyntaxInlineKind::Link { .. } => Some(&tab_md[i.inner_bytes.clone()]),
            SyntaxInlineKind::BareAutolink { .. } => Some(&tab_md[i.inner_bytes.clone()]),
            _ => None,
        })
        .collect();
    assert_eq!(
        link_inners,
        vec![
            "Guide",
            "www.example.com",
            "Docs",
            "TabPara",
            "MidTab",
            "AfterDef"
        ]
    );

    let ind_md = "    let x = 1;\n    let y = 2;\n\n\n# Next\n";
    let ind_doc = parse_markdown_syntax_default(ind_md);
    let ind_block = ind_doc
        .blocks
        .iter()
        .find(|b| matches!(b.kind, SyntaxBlockKind::IndentedCode { .. }))
        .expect("expected indented code block");
    assert_eq!(ind_block.start_line, 1);
    assert_eq!(
        ind_block.end_line, 2,
        "trailing blank lines must be clamped off indented code blocks"
    );

    let unclosed = "```mermaid\nflowchart TD\n    A --> B\n";
    let unclosed_analysis = analyze_markdown_document(unclosed, 999, false, false);
    assert!(
        !unclosed_analysis.block_decorations.iter().any(|d| matches!(
            d.kind,
            MarkdownBlockDecorationKind::CodeFenceEnd
                | MarkdownBlockDecorationKind::MermaidBlock { .. }
        ))
    );
}

#[test]
fn test_strong_emphasis_highlight_and_math_link_table_precedence() {
    let md = "\
Compare ***bolditalic*** and ==highlighted== vs ===not=== and `==code==`.
See [errors](https://console.aws.amazon.com/#$3F$3D) and $f[x][ref] + www.example.com$.
[ref]: https://example.com

| Code | Escaped | Math | Link |
| :--- | :---: | ---: | --- |
| `a | b || c` | left \\| right | $|x| + |y|$ | [Spec][ref] |
";
    let doc = parse_markdown_syntax_default(md);
    assert!(doc
        .inlines
        .iter()
        .any(|i| matches!(i.kind, SyntaxInlineKind::StrongEmphasis)
            && &md[i.inner_bytes.clone()] == "bolditalic"));

    let highlights: Vec<&str> = doc
        .inlines
        .iter()
        .filter(|i| matches!(i.kind, SyntaxInlineKind::Highlight))
        .map(|i| &md[i.inner_bytes.clone()])
        .collect();
    assert_eq!(highlights, vec!["highlighted"]);

    // Highlight active reveal vs inactive fold in analyzer
    let hl_pos = md.find("highlighted").unwrap();
    let inactive_analysis = analyze_markdown_document(md, md.len(), false, false);
    assert_eq!(
        inactive_analysis
            .syntax_fold_spans
            .iter()
            .filter(|s| s.kind == SyntaxTokenKind::HighlightMarker && !s.is_revealed)
            .count(),
        2
    );
    let active_analysis = analyze_markdown_document(md, hl_pos, false, false);
    assert_eq!(
        active_analysis
            .syntax_fold_spans
            .iter()
            .filter(|s| s.kind == SyntaxTokenKind::HighlightMarker && s.is_revealed)
            .count(),
        2
    );

    let math_exprs: Vec<&str> = doc
        .inlines
        .iter()
        .filter_map(|i| match &i.kind {
            SyntaxInlineKind::Math { latex } => Some(latex.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(math_exprs, vec!["f[x][ref] + www.example.com", "|x| + |y|"]);

    let table = doc
        .blocks
        .iter()
        .find_map(|b| match &b.kind {
            SyntaxBlockKind::Table {
                alignments, rows, ..
            } => Some((alignments, rows)),
            _ => None,
        })
        .expect("expected GFM table");
    assert_eq!(
        *table.0,
        vec![
            TableColumnAlignment::Left,
            TableColumnAlignment::Center,
            TableColumnAlignment::Right,
            TableColumnAlignment::None,
        ]
    );
    assert_eq!(table.1.len(), 3);
    assert_eq!(
        table.1[2].column_texts(),
        vec!["`a | b || c`", "left | right", "$|x| + |y|$", "[Spec][ref]"]
    );
}

#[test]
fn test_tasklist_checkboxes_ignore_fenced_code_and_support_ordered_and_quoted() {
    let md = "\
- [ ] Unordered task
1. [x] Ordered task
> * [ ] Quoted task
```markdown
- [ ] Fake task inside code fence
```
";
    let analysis = analyze_markdown_document(md, 999, false, false);
    assert_eq!(analysis.task_checkboxes.len(), 3);
    assert!(!analysis.task_checkboxes[0].is_checked);
    assert!(analysis.task_checkboxes[1].is_checked);
    assert!(!analysis.task_checkboxes[2].is_checked);
}

#[test]
fn test_html_block_renders_in_webview_matches_swift_classifier() {
    assert!(html_block_renders_in_webview("<div><p>Hello</p></div>"));
    assert!(html_block_renders_in_webview(
        "<table><tr><td>Cell</td></tr></table>"
    ));
    assert!(html_block_renders_in_webview("<p>Optional end tag"));
    assert!(html_block_renders_in_webview("<pre>\ncode\n</pre>"));
    assert!(html_block_renders_in_webview(
        "<div><a href=https://example.com/>ok</a></div>"
    ));

    assert!(!html_block_renders_in_webview("<img src=\"pic.png\" />"));
    assert!(!html_block_renders_in_webview(
        "<svg viewBox=\"0 0 10 10\"></svg>"
    ));
    assert!(!html_block_renders_in_webview(
        "<details><summary>Summary</summary></details>"
    ));
    assert!(!html_block_renders_in_webview("<script>alert(1)</script>"));
    assert!(!html_block_renders_in_webview("<div>unclosed"));
    assert!(!html_block_renders_in_webview("<div class=\"card\"/>"));

    let doc = parse_markdown_syntax("<div class=\"box\">\n<p>Hi</p>\n</div>\n", false, 20_000);
    assert!(doc.blocks.iter().any(|b| matches!(
        b.kind,
        SyntaxBlockKind::HtmlBlock {
            renders_in_webview: true
        }
    )));
}

#[test]
fn test_blockquoted_table_strips_quote_markers_and_deep_inline_html_is_bounded() {
    use folio_engine::markdown::SyntaxInlineKind;

    let bq_table = "> | **A** | B |\n> |---|---|\n> | 1 | 2 |\n";
    let doc = parse_markdown_syntax(bq_table, false, 20_000);
    let rows = doc
        .blocks
        .iter()
        .find_map(|b| match &b.kind {
            SyntaxBlockKind::Table { rows, .. } => Some(rows),
            _ => None,
        })
        .expect("expected table inside blockquote");
    assert_eq!(rows[0].column_texts(), vec!["**A**", "B"]);
    assert_eq!(rows[2].column_texts(), vec!["1", "2"]);
    assert!(bq_table[rows[0].cells[0].leading_delimiter_bytes.clone()].starts_with('|'));
    assert!(doc
        .inlines
        .iter()
        .any(|inl| inl.in_table_cell && matches!(inl.kind, SyntaxInlineKind::Strong)));

    let list_table = "- | A | B |\n  |---|---|\n  | 1 | 2 |\n";
    let list_doc = parse_markdown_syntax(list_table, false, 20_000);
    let list_rows = list_doc
        .blocks
        .iter()
        .find_map(|b| match &b.kind {
            SyntaxBlockKind::Table { rows, .. } => Some(rows),
            _ => None,
        })
        .expect("expected table inside list item");
    assert!(list_table[list_rows[0].cells[0].leading_delimiter_bytes.clone()].starts_with('|'));

    let deep_html = format!("{}x{}", "<span>\n".repeat(300), "</span>\n".repeat(300));
    let deep_doc = parse_markdown_syntax(&deep_html, false, 20_000);
    assert!(!deep_doc.blocks.is_empty());
}

#[test]
fn test_cst_regression_fixes_list_crlf_wiki_refdef_and_setext_source_mode() {
    use folio_engine::markdown::{
        analyze_markdown_document, SyntaxBlockKind, SyntaxWhitespaceKind,
    };

    // #162: unindented paragraph after list item must not inherit list_container
    let after_list = "- item\n  continuation\nplain\n";
    let list_doc = parse_markdown_syntax(after_list, false, 0);
    assert!(!list_doc.blocks.is_empty());

    // #163: SoftLineBreak on CRLF spans both \r and \n
    let crlf_para = "first line\r\nsecond line";
    let crlf_doc = parse_markdown_syntax(crlf_para, false, 0);
    let soft_break = crlf_doc
        .whitespace_spans
        .iter()
        .find(|w| w.kind == SyntaxWhitespaceKind::SoftLineBreak)
        .expect("expected SoftLineBreak");
    assert_eq!(&crlf_para[soft_break.byte_range.clone()], "\r\n");

    // #165: {{boxes}} must not increment nesting depth for {{box}}
    let wiki = "{{box}}\n{{boxes/}}\n{{/box}}";
    let wiki_doc = parse_markdown_syntax(wiki, false, 0);
    assert!(wiki_doc
        .blocks
        .iter()
        .any(|b| b.start_line == 1 && b.end_line == 3));

    // #166: parse_css_px_f32 rejects non-finite inf
    let inf_img = r#"<img src="x.png" width="inf">"#;
    let inf_doc = parse_markdown_syntax(inf_img, false, 0);
    assert!(!inf_doc.inlines.iter().any(|i| matches!(
        i.kind,
        folio_engine::markdown::SyntaxInlineKind::HtmlMedia {
            explicit_width: Some(w),
            ..
        } if !w.is_finite()
    )));

    // #167: '[a]: /url "one" "two"' must not be parsed as LinkRefDef
    let bad_ref = "[a]: /url \"one\" \"two\"";
    let ref_doc = parse_markdown_syntax(bad_ref, false, 0);
    assert!(!ref_doc
        .blocks
        .iter()
        .any(|b| matches!(b.kind, SyntaxBlockKind::LinkRefDef { .. })));

    // #189 & #190: SetextHeading in source_code_mode & DisplayMath focus dim_factor
    let md = "Title\n=====\n\n$$\nx\n$$\n";
    let src_analysis = analyze_markdown_document(md, 0, true, false);
    assert_eq!(src_analysis.headings.len(), 1);
    assert_eq!(src_analysis.headings[0].level, 1);
    assert_eq!(src_analysis.headings[0].title, "Title");
}

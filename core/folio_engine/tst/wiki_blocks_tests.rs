use folio_engine::markdown::{parse_markdown_syntax_default, SyntaxBlockKind};

/// Inclusive line ranges of the web view HTML blocks in `markdown`.
fn webview_blocks(markdown: &str) -> Vec<(u32, u32)> {
    parse_markdown_syntax_default(markdown)
        .blocks
        .iter()
        .filter(|b| {
            matches!(
                b.kind,
                SyntaxBlockKind::HtmlBlock {
                    renders_in_webview: true
                }
            )
        })
        .map(|b| (b.start_line, b.end_line))
        .collect()
}

fn has_setext_heading(markdown: &str) -> bool {
    parse_markdown_syntax_default(markdown)
        .blocks
        .iter()
        .any(|b| matches!(b.kind, SyntaxBlockKind::SetextHeading { .. }))
}

#[test]
fn front_matter_renders_in_webview_instead_of_a_setext_heading() {
    let md = "---\ntitle: 'Notes'\nlayout: 'page'\n---\n\nBody text.\n";
    assert_eq!(webview_blocks(md), vec![(1, 4)]);
    assert!(!has_setext_heading(md));
}

#[test]
fn front_matter_needs_a_key_line_and_a_closing_delimiter() {
    assert!(webview_blocks("---\nNot yaml\n---\n").is_empty());
    assert!(webview_blocks("---\ntitle: x\nno close\n").is_empty());
    assert!(webview_blocks("Intro\n\n---\ntitle: x\n---\n").is_empty());
}

#[test]
fn self_closing_macro_line_is_one_block() {
    let md = "Text\n\n{{chart name=\"Status\" args=\"a=b|c=d\"/}}\n\nMore.\n";
    assert_eq!(webview_blocks(md), vec![(3, 3)]);
}

#[test]
fn container_macro_spans_to_its_matching_close() {
    let md = concat!(
        "{{showhide showmessage=\"Show\" hidemessage=\"Hide\"}}\n",
        "{{html}}<ul><li><a href=\"https://x\">x</a></li></ul>{{/html}}\n",
        "{{/showhide}}\n",
        "\n",
        "{{showhide showmessage=\"Show}}\"}}\n",
        "{{iframe url=\"https://y\" height=\"900\"/}}\n",
        "{{/showhide}}\n",
    );
    assert_eq!(webview_blocks(md), vec![(1, 3), (5, 7)]);
}

#[test]
fn nested_same_name_containers_close_at_the_outer_end() {
    let md = "{{box}}\n{{box}}\ninner\n{{/box}}\n{{/box}}\nafter\n";
    assert_eq!(webview_blocks(md), vec![(1, 5)]);
}

#[test]
fn unclosed_or_inline_macros_stay_prose() {
    assert!(webview_blocks("{{showhide}}\nnever closed\n").is_empty());
    assert!(webview_blocks("Prose with {{toc/}} inside.\n").is_empty());
    assert!(webview_blocks("{{ not a macro }}\n").is_empty());
    assert!(webview_blocks("{{/showhide}}\n").is_empty());
}

#[test]
fn macros_in_code_fences_are_not_claimed() {
    let md = "```\n{{toc/}}\n```\n";
    assert!(webview_blocks(md).is_empty());
}

#[test]
fn macro_line_next_to_prose_splits_the_paragraph() {
    let md = "Before\n{{toc/}}\nAfter\n";
    assert_eq!(webview_blocks(md), vec![(2, 2)]);
    let doc = parse_markdown_syntax_default(md);
    let paragraph_lines: Vec<u32> = doc
        .blocks
        .iter()
        .filter(|b| !b.in_webview_html_block)
        .filter(|b| matches!(b.kind, SyntaxBlockKind::Paragraph { .. }))
        .map(|b| b.start_line)
        .collect();
    assert_eq!(paragraph_lines, vec![1, 3]);
}

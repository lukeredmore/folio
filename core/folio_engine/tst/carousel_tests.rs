use folio_engine::markdown::{
    analyze_markdown_document_with_options, is_carousel_slide_separator, split_carousel_slides,
    MarkdownBlockDecorationKind,
};

#[test]
fn recognizes_slide_separators_case_insensitively() {
    assert!(is_carousel_slide_separator("<!-- slide -->"));
    assert!(is_carousel_slide_separator("  <!--  SLIDE  -->  "));
    assert!(is_carousel_slide_separator("<!--slide-->"));
    assert!(!is_carousel_slide_separator("<!-- not a slide -->"));
    assert!(!is_carousel_slide_separator("slide"));
}

#[test]
fn splits_slides_and_ignores_separators_inside_nested_fences() {
    let body = "\
![Before](/tmp/before.png)
<!-- slide -->
```markdown
Inside code:
<!-- slide -->
still same slide
```
<!-- slide -->
![After](/tmp/after.png)";

    let slides = split_carousel_slides(body);
    assert_eq!(slides.len(), 3);
    assert_eq!(slides[0], "![Before](/tmp/before.png)");
    assert!(slides[1].contains("<!-- slide -->"));
    assert!(slides[1].contains("still same slide"));
    assert_eq!(slides[2], "![After](/tmp/after.png)");
}

#[test]
fn analyzer_emits_carousel_block_for_four_backtick_fence() {
    let doc = "# Artifact\n\n\
````carousel\n\
![Before](/tmp/before.jpg)\n\
<!-- slide -->\n\
```python\n\
def example():\n\
    print(\"Code in carousel\")\n\
```\n\
````\n\n\
Trailing paragraph.\n";

    let analysis = analyze_markdown_document_with_options(doc, 0, false, false, true, false);
    let carousel = analysis
        .block_decorations
        .iter()
        .find_map(|dec| match &dec.kind {
            MarkdownBlockDecorationKind::CarouselBlock { slides, is_active } => {
                Some((slides, *is_active))
            }
            _ => None,
        });

    let (slides, is_active) = carousel.expect("expected CarouselBlock decoration");
    assert!(!is_active);
    assert_eq!(slides.len(), 2);
    assert_eq!(slides[0], "![Before](/tmp/before.jpg)");
    assert!(slides[1].starts_with("```python"));
}

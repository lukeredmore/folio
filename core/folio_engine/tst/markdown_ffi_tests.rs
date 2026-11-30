use std::ffi::CString;
use std::ptr;
use std::slice;

use folio_engine::ffi::markdown_syntax_ffi::{
    OTMarkdownBlockRecord, OTMarkdownInlineRecord, OTMarkdownLineRecord, OTMarkdownLineRegion,
    OTMarkdownParagraphSpan, OTMarkdownSubLine, OTMarkdownSyntaxResult, OTMarkdownTableCell,
    OTMarkdownTableRow, OTMarkdownWhitespaceSpan, OTStringSlice, OTUtf16Range,
    OT_MD_BLOCK_FLAG_HAS_CLOSING_DELIM, OT_MD_BLOCK_FLAG_HAS_LIST_CONTAINER,
    OT_MD_BLOCK_FLAG_HTML_BLOCK_FALLBACK, OT_MD_BLOCK_FLAG_IS_ORDERED,
    OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW, OT_MD_HTML_TAG_KBD, OT_MD_INL_CODE,
    OT_MD_INL_FLAG_HTML_BLOCK_FALLBACK, OT_MD_INL_FLAG_IN_TABLE_CELL,
    OT_MD_INL_FLAG_IS_ANCHOR_IMAGE, OT_MD_INL_FLAG_IS_VIDEO, OT_MD_INL_FLAG_MULTILINE_SOFT_JOINED,
    OT_MD_INL_FLAG_SPACE_STRIPPED, OT_MD_INL_HTML_MEDIA, OT_MD_INL_HTML_PAIRED,
    OT_MD_INL_HTML_SUBTYPE_MASK, OT_MD_INL_IMAGE, OT_MD_INL_LINK, OT_MD_INL_MATH,
    OT_MD_LINE_FLAG_OVER_MAX_LEN, OT_MD_SYNTAX_ATX_HEADING, OT_MD_SYNTAX_BLOCKQUOTE_LINE,
    OT_MD_SYNTAX_FENCED_CODE, OT_MD_SYNTAX_HTML_BLOCK, OT_MD_SYNTAX_LINK_REF_DEF,
    OT_MD_SYNTAX_LIST_ITEM_LINE, OT_MD_SYNTAX_PARAGRAPH_LINE, OT_MD_SYNTAX_TABLE,
    OT_MD_SYNTAX_THEMATIC_BREAK, OT_MD_WS_INACTIVE_COLLAPSE, OT_MD_WS_JOINED_CONTINUATION_EDGE,
    OT_MD_WS_SOFT_LINE_BREAK, OT_UTF16_LOC_NONE,
};
use folio_engine::ffi::{
    ot_engine_free_markdown_syntax, ot_engine_has_markdown_block_context_syntax,
    ot_engine_markdown_matches_outside_regions, ot_engine_parse_markdown_syntax,
};

struct OwnedSyntax {
    ptr: *mut OTMarkdownSyntaxResult,
}

impl OwnedSyntax {
    fn parse(md: &str, source_mode: bool, max_line_u16: u32) -> Self {
        let cstr = CString::new(md).expect("valid C string");
        let ptr =
            unsafe { ot_engine_parse_markdown_syntax(cstr.as_ptr(), source_mode, max_line_u16) };
        assert!(!ptr.is_null());
        Self { ptr }
    }

    fn res(&self) -> &OTMarkdownSyntaxResult {
        unsafe { &*self.ptr }
    }

    fn lines(&self) -> &[OTMarkdownLineRecord] {
        let r = self.res();
        if r.line_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.lines, r.line_count) }
        }
    }

    fn paragraphs(&self) -> &[OTMarkdownParagraphSpan] {
        let r = self.res();
        if r.paragraph_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.paragraphs, r.paragraph_count) }
        }
    }

    fn blocks(&self) -> &[OTMarkdownBlockRecord] {
        let r = self.res();
        if r.block_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.blocks, r.block_count) }
        }
    }

    fn sub_lines(&self) -> &[OTMarkdownSubLine] {
        let r = self.res();
        if r.sub_line_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.sub_lines, r.sub_line_count) }
        }
    }

    fn table_rows(&self) -> &[OTMarkdownTableRow] {
        let r = self.res();
        if r.table_row_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.table_rows, r.table_row_count) }
        }
    }

    fn table_cells(&self) -> &[OTMarkdownTableCell] {
        let r = self.res();
        if r.table_cell_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.table_cells, r.table_cell_count) }
        }
    }

    fn inlines(&self) -> &[OTMarkdownInlineRecord] {
        let r = self.res();
        if r.inline_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.inlines, r.inline_count) }
        }
    }

    fn whitespace(&self) -> &[OTMarkdownWhitespaceSpan] {
        let r = self.res();
        if r.whitespace_count == 0 {
            &[]
        } else {
            unsafe { slice::from_raw_parts(r.whitespace, r.whitespace_count) }
        }
    }

    fn str_slice(&self, s: OTStringSlice) -> &str {
        if s.len == 0 {
            return "";
        }
        let r = self.res();
        let arena =
            unsafe { slice::from_raw_parts(r.string_arena as *const u8, r.string_arena_len) };
        std::str::from_utf8(&arena[s.offset as usize..(s.offset + s.len) as usize])
            .expect("valid UTF-8 arena slice")
    }
}

impl Drop for OwnedSyntax {
    fn drop(&mut self) {
        unsafe { ot_engine_free_markdown_syntax(self.ptr) };
    }
}

fn slice_utf16(text: &str, r: OTUtf16Range) -> String {
    assert_ne!(r.loc, OT_UTF16_LOC_NONE, "expected present UTF-16 range");
    let units: Vec<u16> = text.encode_utf16().collect();
    let start = r.loc as usize;
    let end = start + (r.len as usize);
    String::from_utf16(&units[start..end]).expect("valid UTF-16 boundary")
}

#[test]
fn test_ffi_null_safety_empty_and_source_code_mode() {
    unsafe {
        ot_engine_free_markdown_syntax(ptr::null_mut());
        let null_res = ot_engine_parse_markdown_syntax(ptr::null(), false, 20_000);
        assert!(!null_res.is_null());
        assert_eq!((*null_res).block_count, 0);
        assert!((*null_res).blocks.is_null());
        assert!((*null_res).string_arena.is_null());
        ot_engine_free_markdown_syntax(null_res);
    }

    let md = "# Top Heading\n```rust\n# Not A Heading\n```\n## Second Heading ##\n";
    let syn = OwnedSyntax::parse(md, true, 20_000);
    assert_eq!(syn.inlines().len(), 0);
    assert_eq!(syn.whitespace().len(), 0);
    let headings: Vec<_> = syn
        .blocks()
        .iter()
        .filter(|b| b.kind == OT_MD_SYNTAX_ATX_HEADING)
        .collect();
    assert_eq!(headings.len(), 2);
    assert_eq!(syn.str_slice(headings[0].primary_text), "Top Heading");
    assert_eq!(headings[0].range_c, OTUtf16Range::NONE);
    assert_eq!(syn.str_slice(headings[1].primary_text), "Second Heading");
    assert_eq!(slice_utf16(md, headings[1].range_c), " ##");

    let fences: Vec<_> = syn
        .blocks()
        .iter()
        .filter(|b| b.kind == OT_MD_SYNTAX_FENCED_CODE)
        .collect();
    assert_eq!(fences.len(), 1);
    assert_eq!(fences[0].start_line, 2);
    assert_eq!(fences[0].end_line, 4);
    assert_ne!(fences[0].flags & OT_MD_BLOCK_FLAG_HAS_CLOSING_DELIM, 0);
}

#[test]
fn test_ffi_utf16_offsets_combining_marks_zwj_emoji_and_zero_loc_disambiguation() {
    // Line 1 starts at UTF-16 loc 0 with "- " (0 leading whitespace -> loc: 0, len: 0, NOT NONE!).
    let md = "- Cafe\u{301} 👩‍👩‍👧 ` spaced ` and [🦀 link](https://e.co/a)!\n";
    let syn = OwnedSyntax::parse(md, false, 20_000);

    let list = syn
        .blocks()
        .iter()
        .find(|b| b.kind == OT_MD_SYNTAX_LIST_ITEM_LINE)
        .expect("expected list item");
    assert_eq!(
        list.range_a,
        OTUtf16Range { loc: 0, len: 0 },
        "present zero-length leading_ws at start of doc must have loc 0, never OT_UTF16_LOC_NONE"
    );
    assert_eq!(
        list.range_d,
        OTUtf16Range::NONE,
        "non-task list box_range must be NONE"
    );
    assert_eq!(slice_utf16(md, list.range_b), "-");
    assert_eq!(slice_utf16(md, list.range_c), " ");

    let code = syn
        .inlines()
        .iter()
        .find(|i| i.kind == OT_MD_INL_CODE)
        .expect("expected code span");
    assert_ne!(code.flags & OT_MD_INL_FLAG_SPACE_STRIPPED, 0);
    assert_eq!(slice_utf16(md, code.open_range), "` ");
    assert_eq!(slice_utf16(md, code.inner_range), "spaced");
    assert_eq!(slice_utf16(md, code.close_range), " `");

    let link = syn
        .inlines()
        .iter()
        .find(|i| i.kind == OT_MD_INL_LINK)
        .expect("expected link after combining mark and ZWJ emoji");
    assert_eq!(slice_utf16(md, link.open_range), "[");
    assert_eq!(slice_utf16(md, link.inner_range), "🦀 link");
    assert_eq!(slice_utf16(md, link.close_range), "](https://e.co/a)");
    assert_eq!(syn.str_slice(link.primary_str), "https://e.co/a");
}

#[test]
fn test_ffi_max_styled_line_utf16_len_20000_skips_long_line_only() {
    let long_line = format!(
        "**bold** {} [skip](https://example.com)",
        "x".repeat(20_005)
    );
    let md = format!("{long_line}\n# Styled After [ok](https://example.org)\n");
    let syn = OwnedSyntax::parse(&md, false, 20_000);

    let lines = syn.lines();
    assert_eq!(lines.len(), 2);
    assert_ne!(lines[0].flags & OT_MD_LINE_FLAG_OVER_MAX_LEN, 0);
    assert_eq!(lines[1].flags & OT_MD_LINE_FLAG_OVER_MAX_LEN, 0);

    assert!(
        syn.inlines().iter().all(|i| i.start_line == 2),
        "line 1 (> 20,000 UTF-16 code units) must not emit inline spans"
    );
    assert!(
        syn.blocks().iter().all(|b| b.start_line == 2),
        "line 1 (> 20,000 UTF-16 code units) must not emit styled block records"
    );
    assert_eq!(syn.inlines().len(), 1);
    assert_eq!(
        syn.str_slice(syn.inlines()[0].primary_str),
        "https://example.org"
    );
}

#[test]
fn test_ffi_html_block_fallback_media_and_webview_flags() {
    let md = "\
# Media

<img src=\"assets/banner.svg\" alt=\"Banner\" width=\"320\" height=\"120\" />

<video src=\"demos/walkthrough.mp4\" title=\"Walkthrough Video\" width=\"480\" height=\"270\"></video>

<details>
<summary>More</summary>
</details>

<div class=\"card\">
<p>Press <kbd>Esc</kbd> now</p>
</div>

[![Badge](https://img.example.com/b.svg)](https://example.com)
";
    let syn = OwnedSyntax::parse(md, false, 20_000);

    let html_blocks: Vec<_> = syn
        .blocks()
        .iter()
        .filter(|b| b.kind == OT_MD_SYNTAX_HTML_BLOCK)
        .collect();
    assert_eq!(html_blocks.len(), 3);
    assert_eq!(
        html_blocks[0].flags & OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW,
        0
    );
    assert_eq!(
        html_blocks[1].flags & OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW,
        0
    );
    assert_ne!(
        html_blocks[2].flags & OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW,
        0
    );
    assert_eq!(
        slice_utf16(md, html_blocks[2].content_range),
        "<div class=\"card\">\n<p>Press <kbd>Esc</kbd> now</p>\n</div>"
    );
    assert!(syn
        .blocks()
        .iter()
        .any(|b| (b.flags & OT_MD_BLOCK_FLAG_HTML_BLOCK_FALLBACK) != 0));

    let media: Vec<_> = syn
        .inlines()
        .iter()
        .filter(|i| i.kind == OT_MD_INL_HTML_MEDIA)
        .collect();
    assert_eq!(media.len(), 2);
    assert_eq!(media[0].flags & OT_MD_INL_FLAG_HTML_BLOCK_FALLBACK, 0);
    assert_eq!(syn.str_slice(media[0].primary_str), "assets/banner.svg");
    assert_eq!(syn.str_slice(media[0].secondary_str), "Banner");
    assert!((media[0].explicit_width - 320.0).abs() < f32::EPSILON);
    assert!((media[0].explicit_height - 120.0).abs() < f32::EPSILON);

    assert_ne!(media[1].flags & OT_MD_INL_FLAG_IS_VIDEO, 0);
    assert_eq!(syn.str_slice(media[1].primary_str), "demos/walkthrough.mp4");
    assert_eq!(
        syn.str_slice(media[1].secondary_str),
        "Walkthrough Video",
        "HTML <video> without alt must fall back to title attribute"
    );

    let kbd = syn
        .inlines()
        .iter()
        .find(|i| {
            i.kind == OT_MD_INL_HTML_PAIRED
                && (i.flags & OT_MD_INL_HTML_SUBTYPE_MASK) == OT_MD_HTML_TAG_KBD
        })
        .expect("expected fallback <kbd> inside webview HTML block");
    assert_ne!(kbd.flags & OT_MD_INL_FLAG_HTML_BLOCK_FALLBACK, 0);
    assert_eq!(slice_utf16(md, kbd.inner_range), "Esc");

    let anchor_img = syn
        .inlines()
        .iter()
        .find(|i| i.kind == OT_MD_INL_IMAGE && (i.flags & OT_MD_INL_FLAG_IS_ANCHOR_IMAGE) != 0)
        .expect("expected anchor badge image");
    assert_eq!(slice_utf16(md, anchor_img.open_range), "[![");
    assert_eq!(slice_utf16(md, anchor_img.inner_range), "Badge");
    assert_eq!(
        syn.str_slice(anchor_img.primary_str),
        "https://img.example.com/b.svg"
    );
}

#[test]
fn test_ffi_soft_breaks_whitespace_and_list_containers() {
    let md = "\
1. First item with [soft
   joined](https://e.co/soft) and [hard  
   broken](https://e.co/hard)
   ```
   nested_code()
   ```
";
    let syn = OwnedSyntax::parse(md, false, 20_000);

    let links: Vec<_> = syn
        .inlines()
        .iter()
        .filter(|i| i.kind == OT_MD_INL_LINK)
        .collect();
    assert_eq!(links.len(), 2);
    assert_eq!(links[0].start_line, 1);
    assert_eq!(links[0].end_line, 2);
    assert_eq!(slice_utf16(md, links[0].open_range), "[");
    assert_eq!(slice_utf16(md, links[0].inner_range), "soft\n   joined");
    assert_ne!(links[0].flags & OT_MD_INL_FLAG_MULTILINE_SOFT_JOINED, 0);

    assert_eq!(links[1].start_line, 2);
    assert_eq!(links[1].end_line, 3);
    assert_eq!(
        links[1].flags & OT_MD_INL_FLAG_MULTILINE_SOFT_JOINED,
        0,
        "link crossing a 2-space hard line break must not set MULTILINE_SOFT_JOINED"
    );

    assert!(syn
        .whitespace()
        .iter()
        .any(|w| w.kind == OT_MD_WS_SOFT_LINE_BREAK && w.line_number == 1));
    assert!(syn
        .whitespace()
        .iter()
        .any(|w| w.kind == OT_MD_WS_JOINED_CONTINUATION_EDGE && w.line_number == 2));
    assert!(syn
        .whitespace()
        .iter()
        .any(|w| w.kind == OT_MD_WS_INACTIVE_COLLAPSE));

    let cont_para = syn
        .blocks()
        .iter()
        .find(|b| b.kind == OT_MD_SYNTAX_PARAGRAPH_LINE && b.start_line == 2)
        .expect("expected continuation paragraph line");
    assert_ne!(cont_para.flags & OT_MD_BLOCK_FLAG_HAS_LIST_CONTAINER, 0);
    assert_ne!(cont_para.flags & OT_MD_BLOCK_FLAG_IS_ORDERED, 0);

    let fence = syn
        .blocks()
        .iter()
        .find(|b| b.kind == OT_MD_SYNTAX_FENCED_CODE)
        .expect("expected nested code fence");
    assert_ne!(fence.flags & OT_MD_BLOCK_FLAG_HAS_LIST_CONTAINER, 0);
    assert_ne!(fence.flags & OT_MD_BLOCK_FLAG_IS_ORDERED, 0);
    assert_eq!(fence.aux_u16, 3);
    assert_eq!(syn.sub_lines().len(), 3);
    assert!(!syn.paragraphs().is_empty());
}

#[test]
fn test_ffi_blockquote_heading_refdef_and_tables() {
    let md = "\
> ## Quoted Heading

[ref]: https://example.com/path \"Link Title\"

| A | B |
| :- | -: |
| **cell**  | val   

| tentative
";
    let syn = OwnedSyntax::parse(md, false, 20_000);

    let bq = syn
        .blocks()
        .iter()
        .find(|b| b.kind == OT_MD_SYNTAX_BLOCKQUOTE_LINE)
        .expect("expected blockquote line");
    assert_eq!(bq.level, 1);
    assert_eq!(bq.aux_u16, 2);
    assert_eq!(slice_utf16(md, bq.range_c), "## ");
    assert_eq!(slice_utf16(md, bq.body_range), "Quoted Heading");

    let ref_def = syn
        .blocks()
        .iter()
        .find(|b| b.kind == OT_MD_SYNTAX_LINK_REF_DEF)
        .expect("expected link reference definition");
    assert_eq!(slice_utf16(md, ref_def.range_a), "[ref]:");
    assert_eq!(slice_utf16(md, ref_def.range_b), "https://example.com/path");
    assert_eq!(slice_utf16(md, ref_def.range_c), "\"Link Title\"");

    let tables: Vec<_> = syn
        .blocks()
        .iter()
        .filter(|b| b.kind == OT_MD_SYNTAX_TABLE)
        .collect();
    assert_eq!(
        tables.len(),
        1,
        "separator-less single-row '| tentative' must stay a normal paragraph per GFM"
    );
    assert_eq!(syn.str_slice(tables[0].primary_text), "lr");
    let rows = syn.table_rows();
    assert_eq!(slice_utf16(md, rows[2].closing_pipe_range), "   ");
    assert!(syn
        .blocks()
        .iter()
        .any(|b| b.kind == OT_MD_SYNTAX_PARAGRAPH_LINE && b.start_line == 9));
    let cell_bold = syn
        .inlines()
        .iter()
        .find(|i| i.start_line == 7)
        .expect("expected bold in table cell");
    assert_ne!(cell_bold.flags & OT_MD_INL_FLAG_IN_TABLE_CELL, 0);
    assert_eq!(syn.table_cells().len(), 6);
}

#[test]
fn test_ffi_matches_outside_regions_shifts_and_reference_link_invalidation() {
    let old_md = "# Intro\n\nEdit here.\n\nSee [Guide][guide] and **after**.\n";
    let new_md = "# Intro\n\nEdited with extra words\nand a second line!\n\nSee [Guide][guide] and **after**.\n";

    let old_syn = OwnedSyntax::parse(old_md, false, 20_000);
    let new_syn = OwnedSyntax::parse(new_md, false, 20_000);

    let utf16_delta =
        (new_md.encode_utf16().count() as i32) - (old_md.encode_utf16().count() as i32);
    let old_region_end_u16 = old_syn.lines()[3].line_range.loc;
    let region = OTMarkdownLineRegion {
        old_start_line: 3,
        old_end_line: 4,
        new_start_line: 3,
        new_end_line: 5,
    };

    let matches = unsafe {
        ot_engine_markdown_matches_outside_regions(
            old_syn.ptr,
            new_syn.ptr,
            &region,
            1,
            utf16_delta,
            1,
            old_region_end_u16,
            4,
        )
    };
    assert!(matches, "shifted AST/CST outside edited region must match");

    // Adding `[guide]: https://example.com` at the bottom resolves `[Guide][guide]` in an
    // earlier unedited region -> must return false so incremental restyle falls back to full!
    let old_unres = "See [Guide][guide] at top.\n\nBottom paragraph.\n";
    let new_res = "See [Guide][guide] at top.\n\n[guide]: https://example.com\n";
    let old_u_syn = OwnedSyntax::parse(old_unres, false, 20_000);
    let new_r_syn = OwnedSyntax::parse(new_res, false, 20_000);
    let bottom_region = OTMarkdownLineRegion {
        old_start_line: 3,
        old_end_line: u32::MAX,
        new_start_line: 3,
        new_end_line: u32::MAX,
    };
    let delta_res =
        (new_res.encode_utf16().count() as i32) - (old_unres.encode_utf16().count() as i32);
    let matches_after_def = unsafe {
        ot_engine_markdown_matches_outside_regions(
            old_u_syn.ptr,
            new_r_syn.ptr,
            &bottom_region,
            1,
            delta_res,
            0,
            old_u_syn.lines()[2].line_range.loc,
            4,
        )
    };
    assert!(
        !matches_after_def,
        "new reference definition resolving an earlier link outside regions must return false"
    );
}

#[test]
fn test_ffi_has_markdown_block_context_syntax() {
    let check = |s: &str, starts_doc: bool| -> bool {
        let c = CString::new(s).unwrap();
        unsafe { ot_engine_has_markdown_block_context_syntax(c.as_ptr(), starts_doc) }
    };

    assert!(unsafe { !ot_engine_has_markdown_block_context_syntax(ptr::null(), true) });
    assert!(check("   ```rust\n", false));
    assert!(check("~~~\n", false));
    assert!(check("$$\n", false));
    assert!(check("<div>hello</div>", false));
    assert!(check("inline <SVG width='10'/>", false));
    assert!(check("closing </svg> mid-line", false));
    assert!(check("| :--- | :---: |", false));
    assert!(check("---\ntitle: Doc", true));

    assert!(!check("---\ntitle: Doc", false));
    assert!(!check("line 1\n---", true));
    assert!(!check("plain prose with `code`, $x + y$, and a < b", true));
    assert!(!check("`|` ---", false));
}

#[test]
fn test_ffi_currency_dollars_link_ref_thematic_break_and_pre_block_bounds() {
    let md = concat!(
        "Costs $5 and $10 today, but $E = mc^2$ renders.\n\n",
        "[ref]: https://example.com/path \"Link Title\"\n",
        "---\n\n",
        "<pre>\n",
        "$ du -sh ~/workplace\n",
        "</pre>\n",
    );
    let syn = OwnedSyntax::parse(md, false, 20_000);

    let math_spans: Vec<_> = syn
        .inlines()
        .iter()
        .filter(|i| i.kind == OT_MD_INL_MATH)
        .map(|i| syn.str_slice(i.primary_str).to_string())
        .collect();
    assert_eq!(math_spans, vec!["E = mc^2"]);

    assert!(syn
        .blocks()
        .iter()
        .any(|b| b.kind == OT_MD_SYNTAX_LINK_REF_DEF && b.start_line == 3));
    assert!(syn
        .blocks()
        .iter()
        .any(|b| b.kind == OT_MD_SYNTAX_THEMATIC_BREAK && b.start_line == 4));

    let pre_blk = syn
        .blocks()
        .iter()
        .find(|b| b.kind == OT_MD_SYNTAX_HTML_BLOCK)
        .expect("expected HTML_BLOCK for <pre>");
    assert_eq!((pre_blk.start_line, pre_blk.end_line), (6, 8));
    assert_ne!(pre_blk.flags & OT_MD_BLOCK_FLAG_RENDERS_IN_WEBVIEW, 0);
}

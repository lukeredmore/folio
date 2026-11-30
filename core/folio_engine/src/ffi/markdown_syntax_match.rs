use std::slice;

use super::ffi_catch_unwind;
use super::markdown_syntax_ffi::{
    OTMarkdownBlockRecord, OTMarkdownInlineRecord, OTMarkdownLineRegion, OTMarkdownParagraphSpan,
    OTMarkdownSubLine, OTMarkdownSyntaxResult, OTMarkdownTableCell, OTMarkdownTableRow,
    OTMarkdownWhitespaceSpan, OTStringSlice, OTUtf16Range, OT_MD_SYNTAX_TABLE, OT_UTF16_LOC_NONE,
};

#[derive(Clone, Copy)]
struct ShiftSpec {
    utf16_delta: i32,
    line_delta: i32,
    old_boundary_utf16: u32,
    old_boundary_line: u32,
}

impl ShiftSpec {
    const fn shift_line(self, old_line: u32) -> u32 {
        if old_line >= self.old_boundary_line {
            let shifted = (old_line as i64) + (self.line_delta as i64);
            if shifted <= 0 {
                0
            } else {
                shifted as u32
            }
        } else {
            old_line
        }
    }

    const fn shift_range(self, range: OTUtf16Range) -> OTUtf16Range {
        if range.loc == OT_UTF16_LOC_NONE {
            return range;
        }
        let loc = if range.loc >= self.old_boundary_utf16 {
            let shifted = (range.loc as i64) + (self.utf16_delta as i64);
            if shifted <= 0 {
                0
            } else {
                shifted as u32
            }
        } else {
            range.loc
        };
        OTUtf16Range {
            loc,
            len: range.len,
        }
    }
}

struct SyntaxSlices<'a> {
    paragraphs: &'a [OTMarkdownParagraphSpan],
    blocks: &'a [OTMarkdownBlockRecord],
    sub_lines: &'a [OTMarkdownSubLine],
    table_rows: &'a [OTMarkdownTableRow],
    table_cells: &'a [OTMarkdownTableCell],
    inlines: &'a [OTMarkdownInlineRecord],
    whitespace: &'a [OTMarkdownWhitespaceSpan],
    arena: &'a [u8],
}

impl<'a> SyntaxSlices<'a> {
    unsafe fn from_result(res: &'a OTMarkdownSyntaxResult) -> Self {
        Self {
            paragraphs: raw_slice(res.paragraphs, res.paragraph_count),
            blocks: raw_slice(res.blocks, res.block_count),
            sub_lines: raw_slice(res.sub_lines, res.sub_line_count),
            table_rows: raw_slice(res.table_rows, res.table_row_count),
            table_cells: raw_slice(res.table_cells, res.table_cell_count),
            inlines: raw_slice(res.inlines, res.inline_count),
            whitespace: raw_slice(res.whitespace, res.whitespace_count),
            arena: raw_slice(res.string_arena as *const u8, res.string_arena_len),
        }
    }

    fn str_bytes(&self, s: OTStringSlice) -> &'a [u8] {
        if s.len == 0 {
            return &[];
        }
        let start = s.offset as usize;
        let end = start.saturating_add(s.len as usize);
        self.arena.get(start..end).unwrap_or(&[])
    }
}

unsafe fn raw_slice<'a, T>(ptr: *const T, len: usize) -> &'a [T] {
    if ptr.is_null() || len == 0 {
        &[]
    } else {
        slice::from_raw_parts(ptr, len)
    }
}

/// Compares `old_syntax` vs `new_syntax` outside `regions` in linear time after shifting
/// post-edit UTF-16 offsets and 1-based line numbers. Returns `false` if any item straddles
/// a region boundary or differs outside `regions`.
///
/// # Safety
/// `old_syntax` and `new_syntax` must be null or valid `OTMarkdownSyntaxResult` pointers, and
/// `regions` must be valid for `region_count` elements when `region_count > 0`.
#[no_mangle]
pub unsafe extern "C" fn ot_engine_markdown_matches_outside_regions(
    old_syntax: *const OTMarkdownSyntaxResult,
    new_syntax: *const OTMarkdownSyntaxResult,
    regions: *const OTMarkdownLineRegion,
    region_count: usize,
    utf16_delta_after_edit: i32,
    line_delta_after_edit: i32,
    old_boundary_utf16: u32,
    old_boundary_line: u32,
) -> bool {
    ffi_catch_unwind(false, || {
        if old_syntax.is_null() || new_syntax.is_null() || (region_count > 0 && regions.is_null()) {
            return false;
        }
        let reg_slice = raw_slice(regions, region_count);
        let old_s = SyntaxSlices::from_result(&*old_syntax);
        let new_s = SyntaxSlices::from_result(&*new_syntax);
        let shift = ShiftSpec {
            utf16_delta: utf16_delta_after_edit,
            line_delta: line_delta_after_edit,
            old_boundary_utf16,
            old_boundary_line,
        };

        paragraphs_match(&old_s, &new_s, reg_slice, shift)
            && blocks_match(&old_s, &new_s, reg_slice, shift)
            && inlines_match(&old_s, &new_s, reg_slice, shift)
            && whitespace_match(&old_s, &new_s, reg_slice, shift)
    })
}

fn is_outside(
    start_line: u32,
    end_line: u32,
    regions: &[OTMarkdownLineRegion],
    is_old: bool,
) -> Option<bool> {
    for reg in regions {
        let first = if is_old {
            reg.old_start_line
        } else {
            reg.new_start_line
        };
        let last = if is_old {
            reg.old_end_line
        } else {
            reg.new_end_line
        };
        if start_line >= first && end_line < last {
            return Some(false);
        }
        if !(end_line < first || start_line >= last) {
            return None;
        }
    }
    Some(true)
}

fn paragraphs_match(
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    regions: &[OTMarkdownLineRegion],
    shift: ShiftSpec,
) -> bool {
    let (mut oi, mut ni) = (0usize, 0usize);
    loop {
        while oi < old_s.paragraphs.len() {
            let p = &old_s.paragraphs[oi];
            match is_outside(p.start_line, p.end_line, regions, true) {
                Some(true) => break,
                Some(false) => oi += 1,
                None => return false,
            }
        }
        while ni < new_s.paragraphs.len() {
            let p = &new_s.paragraphs[ni];
            match is_outside(p.start_line, p.end_line, regions, false) {
                Some(true) => break,
                Some(false) => ni += 1,
                None => return false,
            }
        }
        if oi == old_s.paragraphs.len() && ni == new_s.paragraphs.len() {
            return true;
        }
        if oi >= old_s.paragraphs.len() || ni >= new_s.paragraphs.len() {
            return false;
        }
        let (op, np) = (&old_s.paragraphs[oi], &new_s.paragraphs[ni]);
        if shift.shift_line(op.start_line) != np.start_line
            || shift.shift_line(op.end_line) != np.end_line
            || op.start_utf8_col != np.start_utf8_col
        {
            return false;
        }
        oi += 1;
        ni += 1;
    }
}

fn blocks_match(
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    regions: &[OTMarkdownLineRegion],
    shift: ShiftSpec,
) -> bool {
    let (mut oi, mut ni) = (0usize, 0usize);
    loop {
        while oi < old_s.blocks.len() {
            let b = &old_s.blocks[oi];
            match is_outside(b.start_line, b.end_line, regions, true) {
                Some(true) => break,
                Some(false) => oi += 1,
                None => return false,
            }
        }
        while ni < new_s.blocks.len() {
            let b = &new_s.blocks[ni];
            match is_outside(b.start_line, b.end_line, regions, false) {
                Some(true) => break,
                Some(false) => ni += 1,
                None => return false,
            }
        }
        if oi == old_s.blocks.len() && ni == new_s.blocks.len() {
            return true;
        }
        if oi >= old_s.blocks.len() || ni >= new_s.blocks.len() {
            return false;
        }
        if !single_block_eq(&old_s.blocks[oi], &new_s.blocks[ni], old_s, new_s, shift) {
            return false;
        }
        oi += 1;
        ni += 1;
    }
}

fn single_block_eq(
    ob: &OTMarkdownBlockRecord,
    nb: &OTMarkdownBlockRecord,
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    shift: ShiftSpec,
) -> bool {
    if ob.kind != nb.kind
        || ob.flags != nb.flags
        || shift.shift_line(ob.start_line) != nb.start_line
        || shift.shift_line(ob.end_line) != nb.end_line
        || ob.level != nb.level
        || ob.aux_u16 != nb.aux_u16
        || shift.shift_range(ob.full_range) != nb.full_range
        || shift.shift_range(ob.content_range) != nb.content_range
        || shift.shift_range(ob.range_a) != nb.range_a
        || shift.shift_range(ob.range_b) != nb.range_b
        || shift.shift_range(ob.range_c) != nb.range_c
        || shift.shift_range(ob.range_d) != nb.range_d
        || shift.shift_range(ob.range_e) != nb.range_e
        || shift.shift_range(ob.body_range) != nb.body_range
        || ob.child_count != nb.child_count
        || old_s.str_bytes(ob.primary_text) != new_s.str_bytes(nb.primary_text)
        || old_s.str_bytes(ob.secondary_text) != new_s.str_bytes(nb.secondary_text)
    {
        return false;
    }
    if ob.child_count == 0 {
        return true;
    }
    if ob.kind == OT_MD_SYNTAX_TABLE {
        table_children_eq(ob, nb, old_s, new_s, shift)
    } else {
        subline_children_eq(ob, nb, old_s, new_s, shift)
    }
}

fn subline_children_eq(
    ob: &OTMarkdownBlockRecord,
    nb: &OTMarkdownBlockRecord,
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    shift: ShiftSpec,
) -> bool {
    let o_start = ob.child_first as usize;
    let n_start = nb.child_first as usize;
    let count = ob.child_count as usize;
    let (Some(o_subs), Some(n_subs)) = (
        old_s.sub_lines.get(o_start..o_start.saturating_add(count)),
        new_s.sub_lines.get(n_start..n_start.saturating_add(count)),
    ) else {
        return false;
    };
    o_subs.iter().zip(n_subs.iter()).all(|(os, ns)| {
        shift.shift_line(os.line_number) == ns.line_number
            && os.role == ns.role
            && os.aux_u16 == ns.aux_u16
            && shift.shift_range(os.line_range) == ns.line_range
            && shift.shift_range(os.content_range) == ns.content_range
    })
}

fn table_children_eq(
    ob: &OTMarkdownBlockRecord,
    nb: &OTMarkdownBlockRecord,
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    shift: ShiftSpec,
) -> bool {
    let o_start = ob.child_first as usize;
    let n_start = nb.child_first as usize;
    let count = ob.child_count as usize;
    let (Some(o_rows), Some(n_rows)) = (
        old_s.table_rows.get(o_start..o_start.saturating_add(count)),
        new_s.table_rows.get(n_start..n_start.saturating_add(count)),
    ) else {
        return false;
    };
    for (orow, nrow) in o_rows.iter().zip(n_rows.iter()) {
        if shift.shift_line(orow.line_number) != nrow.line_number
            || orow.flags != nrow.flags
            || orow.body_row_index != nrow.body_row_index
            || shift.shift_range(orow.line_range) != nrow.line_range
            || shift.shift_range(orow.content_range) != nrow.content_range
            || shift.shift_range(orow.closing_pipe_range) != nrow.closing_pipe_range
            || orow.cell_count != nrow.cell_count
        {
            return false;
        }
        let (oc_s, nc_s, cc) = (
            orow.cell_first as usize,
            nrow.cell_first as usize,
            orow.cell_count as usize,
        );
        let (Some(o_cells), Some(n_cells)) = (
            old_s.table_cells.get(oc_s..oc_s.saturating_add(cc)),
            new_s.table_cells.get(nc_s..nc_s.saturating_add(cc)),
        ) else {
            return false;
        };
        if !o_cells.iter().zip(n_cells.iter()).all(|(oc, nc)| {
            shift.shift_range(oc.leading_delimiter_range) == nc.leading_delimiter_range
                && shift.shift_range(oc.content_range) == nc.content_range
                && shift.shift_range(oc.trailing_spaces_range) == nc.trailing_spaces_range
        }) {
            return false;
        }
    }
    true
}

fn inlines_match(
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    regions: &[OTMarkdownLineRegion],
    shift: ShiftSpec,
) -> bool {
    let (mut oi, mut ni) = (0usize, 0usize);
    loop {
        while oi < old_s.inlines.len() {
            let inl = &old_s.inlines[oi];
            match is_outside(inl.start_line, inl.end_line, regions, true) {
                Some(true) => break,
                Some(false) => oi += 1,
                None => return false,
            }
        }
        while ni < new_s.inlines.len() {
            let inl = &new_s.inlines[ni];
            match is_outside(inl.start_line, inl.end_line, regions, false) {
                Some(true) => break,
                Some(false) => ni += 1,
                None => return false,
            }
        }
        if oi == old_s.inlines.len() && ni == new_s.inlines.len() {
            return true;
        }
        if oi >= old_s.inlines.len() || ni >= new_s.inlines.len() {
            return false;
        }
        let (o_inl, n_inl) = (&old_s.inlines[oi], &new_s.inlines[ni]);
        if o_inl.kind != n_inl.kind
            || o_inl.flags != n_inl.flags
            || shift.shift_line(o_inl.start_line) != n_inl.start_line
            || shift.shift_line(o_inl.end_line) != n_inl.end_line
            || shift.shift_range(o_inl.full_range) != n_inl.full_range
            || shift.shift_range(o_inl.open_range) != n_inl.open_range
            || shift.shift_range(o_inl.inner_range) != n_inl.inner_range
            || shift.shift_range(o_inl.close_range) != n_inl.close_range
            || old_s.str_bytes(o_inl.primary_str) != new_s.str_bytes(n_inl.primary_str)
            || old_s.str_bytes(o_inl.secondary_str) != new_s.str_bytes(n_inl.secondary_str)
            || o_inl.explicit_width.to_bits() != n_inl.explicit_width.to_bits()
            || o_inl.explicit_height.to_bits() != n_inl.explicit_height.to_bits()
        {
            return false;
        }
        oi += 1;
        ni += 1;
    }
}

fn whitespace_match(
    old_s: &SyntaxSlices<'_>,
    new_s: &SyntaxSlices<'_>,
    regions: &[OTMarkdownLineRegion],
    shift: ShiftSpec,
) -> bool {
    let (mut oi, mut ni) = (0usize, 0usize);
    loop {
        while oi < old_s.whitespace.len() {
            let ws = &old_s.whitespace[oi];
            match is_outside(ws.line_number, ws.line_number, regions, true) {
                Some(true) => break,
                Some(false) => oi += 1,
                None => return false,
            }
        }
        while ni < new_s.whitespace.len() {
            let ws = &new_s.whitespace[ni];
            match is_outside(ws.line_number, ws.line_number, regions, false) {
                Some(true) => break,
                Some(false) => ni += 1,
                None => return false,
            }
        }
        if oi == old_s.whitespace.len() && ni == new_s.whitespace.len() {
            return true;
        }
        if oi >= old_s.whitespace.len() || ni >= new_s.whitespace.len() {
            return false;
        }
        let (ows, nws) = (&old_s.whitespace[oi], &new_s.whitespace[ni]);
        if ows.kind != nws.kind
            || ows.flags != nws.flags
            || shift.shift_line(ows.line_number) != nws.line_number
            || shift.shift_range(ows.range) != nws.range
        {
            return false;
        }
        oi += 1;
        ni += 1;
    }
}

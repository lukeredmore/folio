/// Returns true when a line is an Antigravity carousel slide separator comment (`<!-- slide -->`).
pub fn is_carousel_slide_separator(line: &str) -> bool {
    let trimmed = line.trim();
    let Some(rest) = trimmed.strip_prefix("<!--") else {
        return false;
    };
    let Some(inner) = rest.strip_suffix("-->") else {
        return false;
    };
    inner.trim().eq_ignore_ascii_case("slide")
}

/// Splits the body of a fenced `carousel` code block into individual Markdown slides
/// separated by `<!-- slide -->` lines, ignoring separators inside nested code fences.
pub fn split_carousel_slides(body: &str) -> Vec<String> {
    let mut slides: Vec<String> = Vec::new();
    let mut current_lines: Vec<&str> = Vec::new();
    let mut in_nested_fence = false;
    let mut nested_fence_char = b'`';
    let mut nested_fence_len = 0usize;

    for raw_line in body.lines() {
        let line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        if !in_nested_fence {
            if is_carousel_slide_separator(line) {
                push_trimmed_slide(&mut slides, &mut current_lines);
                continue;
            }
            if let Some((fence_char, fence_len)) = parse_opening_fence(line) {
                in_nested_fence = true;
                nested_fence_char = fence_char;
                nested_fence_len = fence_len;
            }
            current_lines.push(line);
        } else {
            if is_closing_fence(line, nested_fence_char, nested_fence_len) {
                in_nested_fence = false;
            }
            current_lines.push(line);
        }
    }

    push_trimmed_slide(&mut slides, &mut current_lines);
    slides
}

fn parse_opening_fence(line: &str) -> Option<(u8, usize)> {
    let bytes = line.as_bytes();
    let leading_spaces = bytes.iter().take_while(|byte| **byte == b' ').count();
    if leading_spaces > 3 {
        return None;
    }
    let rest = line.get(leading_spaces..)?;
    let first = *rest.as_bytes().first()?;
    if first != b'`' && first != b'~' {
        return None;
    }
    let fence_len = rest
        .as_bytes()
        .iter()
        .take_while(|byte| **byte == first)
        .count();
    if fence_len < 3 {
        return None;
    }
    let info = rest.get(fence_len..).unwrap_or("");
    if first == b'`' && info.contains('`') {
        return None;
    }
    Some((first, fence_len))
}

fn is_closing_fence(line: &str, fence_char: u8, min_len: usize) -> bool {
    let leading_spaces = line
        .as_bytes()
        .iter()
        .take_while(|byte| **byte == b' ')
        .count();
    if leading_spaces > 3 {
        return false;
    }
    let Some(rest) = line.get(leading_spaces..) else {
        return false;
    };
    let fence_len = rest
        .as_bytes()
        .iter()
        .take_while(|byte| **byte == fence_char)
        .count();
    if fence_len < min_len {
        return false;
    }
    rest.get(fence_len..)
        .is_some_and(|tail| tail.trim().is_empty())
}

fn push_trimmed_slide(slides: &mut Vec<String>, current_lines: &mut Vec<&str>) {
    let start = current_lines
        .iter()
        .position(|line| !line.trim().is_empty());
    let end = current_lines
        .iter()
        .rposition(|line| !line.trim().is_empty());
    if let (Some(first), Some(last)) = (start, end) {
        if let Some(slice) = current_lines.get(first..=last) {
            slides.push(slice.join("\n"));
        }
    }
    current_lines.clear();
}

fn is_xml_name_start(b: u8) -> bool {
    b.is_ascii_alphabetic() || b == b'_' || b == b':'
}

fn is_xml_name_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b':' | b'.')
}

/// Finds the first boundary-matched XML/HTML attribute `attr_name` in `input`,
/// skipping tag names (`<svg`) and quoted attribute values so hyphenated attributes
/// like `stroke-width="1.5"` or quoted text like `alt="width=10"` never match `width`.
/// Returns `(attr_start, val_start, val_end, attr_end)`.
pub(crate) fn find_xml_attr_span(
    input: &str,
    attr_name: &str,
) -> Option<(usize, usize, usize, usize)> {
    let bytes = input.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'"' || b == b'\'' {
            let after_open = i + 1;
            i = input[after_open..]
                .find(b as char)
                .map_or(bytes.len(), |rel| after_open + rel + 1);
            continue;
        }
        if !is_xml_name_start(b) {
            i += 1;
            continue;
        }
        let name_start = i;
        while i < bytes.len() && is_xml_name_char(bytes[i]) {
            i += 1;
        }
        let name_end = i;
        if name_start > 0 && bytes[name_start - 1] == b'<' {
            continue;
        }
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if bytes.get(i) != Some(&b'=') {
            continue;
        }
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let (val_start, val_end, attr_end) = parse_xml_attr_value(input, bytes, i)?;
        if val_end == val_start && bytes[i] != b'"' && bytes[i] != b'\'' {
            continue;
        }
        if input[name_start..name_end].eq_ignore_ascii_case(attr_name) {
            return Some((name_start, val_start, val_end, attr_end));
        }
        i = attr_end;
    }
    None
}

fn parse_xml_attr_value(input: &str, bytes: &[u8], i: usize) -> Option<(usize, usize, usize)> {
    if bytes[i] == b'"' || bytes[i] == b'\'' {
        let quote = bytes[i] as char;
        let vs = i + 1;
        let end_q = input[vs..].find(quote)?;
        Some((vs, vs + end_q, vs + end_q + 1))
    } else {
        let vs = i;
        let rel_end = input[vs..]
            .find(|c: char| c.is_whitespace() || matches!(c, '>' | '/' | '"' | '\''))
            .unwrap_or(bytes.len() - vs);
        Some((vs, vs + rel_end, vs + rel_end))
    }
}

pub fn extract_xml_attr<'a>(input: &'a str, attr_name: &str) -> Option<&'a str> {
    let (_, val_start, val_end, _) = find_xml_attr_span(input, attr_name)?;
    Some(&input[val_start..val_end])
}

pub(crate) fn remove_xml_attr(tag: &str, attr_name: &str) -> String {
    let mut out = tag.to_string();
    while let Some((attr_start, _, _, attr_end)) = find_xml_attr_span(&out, attr_name) {
        let mut remove_start = attr_start;
        while remove_start > 0 && out.as_bytes()[remove_start - 1].is_ascii_whitespace() {
            remove_start -= 1;
        }
        let next_is_non_ws = out
            .as_bytes()
            .get(attr_end)
            .is_some_and(|b| !b.is_ascii_whitespace() && *b != b'>' && *b != b'/');
        let replacement = if remove_start < attr_start && next_is_non_ws {
            " "
        } else {
            ""
        };
        out.replace_range(remove_start..attr_end, replacement);
    }
    out
}

pub(crate) fn set_xml_attr(tag: &str, attr_name: &str, val: &str) -> String {
    if let Some((attr_start, _, _, attr_end)) = find_xml_attr_span(tag, attr_name) {
        return format!(
            r#"{}{attr_name}="{val}"{}"#,
            &tag[..attr_start],
            &tag[attr_end..]
        );
    }
    let pos = if tag.ends_with("/>") {
        tag.len() - 2
    } else if tag.ends_with('>') {
        tag.len() - 1
    } else {
        tag.len()
    };
    format!(r#"{} {attr_name}="{val}"{}"#, &tag[..pos], &tag[pos..])
}

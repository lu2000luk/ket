//! The text output of macOS `ioreg -r -w 0`: `"Key" = value` lines, where a value may be a nested `{"Key"=value,…}`.

/// The values of `key` in one registry entry's text, wherever they stand (own property or nested), unquoted.
pub fn get<'a>(entry: &'a str, key: &str) -> Option<&'a str> {
    let quoted = format!("\"{key}\"");
    let rest = &entry[entry.find(&quoted)? + quoted.len()..];
    let v = rest.trim_start().strip_prefix('=')?.trim_start();
    if let Some(s) = v.strip_prefix('"') {
        return s.split('"').next();
    }
    Some(v.split([',', '}', '\n']).next()?.trim())
}

pub fn num(entry: &str, key: &str) -> Option<f64> {
    get(entry, key)?.parse().ok()
}

/// One string per matched entry (`+-o Name …` starts each, at the left edge).
pub fn entries(src: &str) -> Vec<&str> {
    let mut at: Vec<usize> =
        src.match_indices("+-o ").map(|(i, _)| i).filter(|i| *i == 0 || src[..*i].ends_with('\n')).collect();
    at.push(src.len());
    at.windows(2).map(|w| &src[w[0]..w[1]]).collect()
}

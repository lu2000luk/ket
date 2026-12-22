//! Include/exclude filters (26 §4.4): each entry is a glob, or a regex written `/…/`; `exclude` wins and an empty
//! `include` keeps everything.

use globset::{GlobBuilder, GlobMatcher};
use regex::Regex;

#[derive(Debug, Clone)]
enum Pattern {
    Glob(GlobMatcher),
    Regex(Regex),
}

impl Pattern {
    fn parse(src: &str) -> Result<Self, String> {
        if src.len() >= 2 && src.starts_with('/') && src.ends_with('/') {
            let body = &src[1..src.len() - 1];
            // anchored so `/eth/` does not match `veth0` by accident; write `/.*eth.*/` for a substring
            Regex::new(&format!("^(?:{body})$")).map(Pattern::Regex).map_err(|e| format!("bad regex {src}: {e}"))
        } else {
            GlobBuilder::new(src)
                .literal_separator(false)
                .build()
                .map(|g| Pattern::Glob(g.compile_matcher()))
                .map_err(|e| format!("bad glob {src}: {e}"))
        }
    }

    fn is_match(&self, s: &str) -> bool {
        match self {
            Pattern::Glob(g) => g.is_match(s),
            Pattern::Regex(r) => r.is_match(s),
        }
    }
}

/// A compiled include/exclude pair.
#[derive(Debug, Clone, Default)]
pub struct Filter {
    include: Vec<Pattern>,
    exclude: Vec<Pattern>,
}

impl Filter {
    pub fn new<S: AsRef<str>>(include: &[S], exclude: &[S]) -> Result<Self, String> {
        let parse = |v: &[S]| v.iter().map(|s| Pattern::parse(s.as_ref())).collect::<Result<Vec<_>, _>>();
        Ok(Self { include: parse(include)?, exclude: parse(exclude)? })
    }

    /// Accepts everything.
    pub fn all() -> Self {
        Self::default()
    }

    /// Whether it accepts everything, so callers can skip reading what it would filter on.
    pub fn is_all(&self) -> bool {
        self.include.is_empty() && self.exclude.is_empty()
    }

    /// One thing with several values (a container's labels): any excluded value drops it, any included one keeps it.
    pub fn allows_any(&self, values: &[String]) -> bool {
        let hit = |v: &[Pattern]| values.iter().any(|s| v.iter().any(|p| p.is_match(s)));
        !hit(&self.exclude) && (self.include.is_empty() || hit(&self.include))
    }

    pub fn allows(&self, s: &str) -> bool {
        if self.exclude.iter().any(|p| p.is_match(s)) {
            return false;
        }
        self.include.is_empty() || self.include.iter().any(|p| p.is_match(s))
    }
}

/// Checks one pattern without building a filter (config validation).
pub fn check_pattern(src: &str) -> Result<(), String> {
    Pattern::parse(src).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;
    use proptest::prelude::*;

    #[test]
    fn globs_regex_and_exclude_wins() {
        let f = Filter::new(&["eth*", "/en[op][0-9]+s[0-9]+/"], &["eth9"]).unwrap();
        assert!(f.allows("eth0"));
        assert!(f.allows("enp0s3"));
        assert!(!f.allows("eth9"));
        assert!(!f.allows("wlan0"));
        assert!(!f.allows("xenp0s3"), "regexes are anchored");
    }

    #[test]
    fn default_interface_excludes() {
        let f = Filter::new::<&str>(&[], &["lo", "veth*", "docker*", "br-*"]).unwrap();
        for bad in ["lo", "veth1a2b", "docker0", "br-0f3a"] {
            assert!(!f.allows(bad), "{bad}");
        }
        assert!(f.allows("eth0"));
        assert!(f.allows("lo0"), "exact name only");
    }

    #[test]
    fn paths_match_across_separators() {
        let f = Filter::new(&["/data*"], &[] as &[&str]).unwrap();
        assert!(f.allows("/data"));
        assert!(f.allows("/data/disk1"));
        assert!(!f.allows("/var"));
    }

    #[test]
    fn bad_patterns_are_errors() {
        assert!(check_pattern("/a(/").is_err());
        assert!(check_pattern("a[").is_err());
    }

    proptest! {
        // exclude always wins over include, whatever the input
        #[test]
        fn exclude_wins(s in "[a-z0-9]{1,12}") {
            let f = Filter::new(&["*"], &[s.as_str()]).unwrap();
            prop_assert!(!f.allows(&s));
        }

        // an empty filter keeps everything; a literal include keeps only that name
        #[test]
        fn empty_keeps_all_and_literal_include_is_exact(s in "[a-z0-9]{1,12}", t in "[a-z0-9]{1,12}") {
            prop_assert!(Filter::all().allows(&s));
            let f = Filter::new(&[s.as_str()], &[] as &[&str]).unwrap();
            prop_assert!(f.allows(&s));
            prop_assert_eq!(f.allows(&t), s == t);
        }
    }
}

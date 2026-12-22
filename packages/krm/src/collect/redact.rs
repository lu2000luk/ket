//! Command lines with their secrets masked (`cmdline = "redacted"`, 26 §4.4). A best effort that prefers to hide too
//! much: values after `=`, the argument after a password-like flag, URL credentials, authorization headers, and long
//! random-looking words.

const MASK: &str = "***";
/// A command line is one label value; longer ones are cut.
pub const MAX_CHARS: usize = 512;
const SECRET_WORDS: &[&str] = &["pass", "pwd", "secret", "token", "key", "auth", "cred", "cookie", "private", "sign"];
/// Bare words (no dash) whose next word is the secret.
const BARE_WORDS: &[&str] = &["password", "passwd", "secret", "token"];

pub fn full(args: &[String]) -> String {
    args.join(" ").chars().take(MAX_CHARS).collect()
}

pub fn redact(args: &[String]) -> String {
    let mut st = State::default();
    let words: Vec<String> = args
        .iter()
        .enumerate()
        .map(|(i, a)| {
            if i > 0 && st.hide_next {
                // the whole argument is the secret, spaces included
                st.hide_next = false;
                return MASK.to_string();
            }
            let mut inner = a.split_whitespace().enumerate();
            let first = if i == 0 { inner.next().map(|(_, w)| url(w)) } else { None };
            first.into_iter().chain(inner.map(|(_, w)| st.word(w))).collect::<Vec<_>>().join(" ")
        })
        .collect();
    full(&words)
}

#[derive(Default)]
struct State {
    hide_next: bool,
    /// Inside a quoted secret: everything up to this quote is hidden.
    quote: Option<char>,
}

impl State {
    /// One whitespace-separated word of an argument (`sh -c "…"` puts a whole command in one).
    fn word(&mut self, w: &str) -> String {
        if let Some(q) = self.quote {
            if w.contains(q) {
                self.quote = None;
            }
            return MASK.into();
        }
        let shown = self.unquoted(w);
        if shown.contains(MASK) {
            self.quote = ['\'', '"'].into_iter().find(|q| w.matches(*q).count() % 2 == 1);
        }
        shown
    }

    fn unquoted(&mut self, w: &str) -> String {
        let lower = w.to_ascii_lowercase();
        let scheme = ["bearer", "basic", "digest"].contains(&lower.trim_matches(['\'', '"']));
        if std::mem::take(&mut self.hide_next) || scheme {
            // `Authorization: Bearer <token>`
            self.hide_next = scheme;
            return MASK.into();
        }
        let w = url(w);
        if let Some((k, _)) = w.split_once('=') {
            return format!("{k}={MASK}");
        }
        let flag = w.starts_with('-');
        let secret = SECRET_WORDS.iter().any(|s| lower.contains(s));
        if let Some((k, v)) = w.split_once(':')
            && secret
            && !w.contains("://")
        {
            self.hide_next = v.is_empty();
            return if v.is_empty() { w.clone() } else { format!("{k}:{MASK}") };
        }
        if (flag && secret) || BARE_WORDS.contains(&lower.as_str()) || ["-p", "-u", "--user"].contains(&w.as_str()) {
            self.hide_next = true;
            return w;
        }
        // `mysql -psecret`, `curl -uname:secret`
        if (w.starts_with("-p") || w.starts_with("-u")) && w.is_char_boundary(2) {
            return format!("{}{MASK}", &w[..2]);
        }
        if random_looking(&w) { MASK.into() } else { w }
    }
}

/// `scheme://user:password@host` without the user and password.
fn url(w: &str) -> String {
    if let Some((scheme, rest)) = w.split_once("://") {
        let end = rest.find('/').unwrap_or(rest.len());
        if let Some(at) = rest[..end].rfind('@') {
            return format!("{scheme}://{MASK}{}", &rest[at..]);
        }
    }
    w.to_string()
}

/// 24 or more key characters with both letters and digits: an API key, a hash or an encoded secret.
fn random_looking(w: &str) -> bool {
    w.len() >= 24
        && w.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-+".contains(&b))
        && w.bytes().any(|b| b.is_ascii_digit())
        && w.bytes().any(|b| b.is_ascii_alphabetic())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(args: &[&str]) -> String {
        redact(&args.iter().map(|a| a.to_string()).collect::<Vec<_>>())
    }

    #[test]
    fn masks_secrets_and_keeps_the_rest() {
        for (args, want) in [
            (&["/usr/bin/node", "server.js", "--port", "8080"][..], "/usr/bin/node server.js --port 8080"),
            (&["app", "--db-password=hunter2", "--level", "info"], "app --db-password=*** --level info"),
            (&["app", "--password", "a b c", "run"], "app --password *** run"),
            (&["mysql", "-phunter2", "-h", "db"], "mysql -p*** -h db"),
            (&["sshpass", "-p", "hunter2", "ssh", "host"], "sshpass -p *** ssh host"),
            (&["curl", "-u", "me:hunter2", "https://x.example/a"], "curl -u *** https://x.example/a"),
            (&["psql", "postgres://me:hunter2@db:5432/app"], "psql postgres://***@db:5432/app"),
            (&["curl", "-H", "Authorization: Bearer hunter2"], "curl -H Authorization: *** ***"),
            (&["curl", "-H", "X-Api-Key: hunter2"], "curl -H X-Api-Key: ***"),
            (&["sh", "-c", "PGPASSWORD=hunter2 psql"], "sh -c PGPASSWORD=*** psql"),
            (&["sh", "-c", "mysql -p'hun ter2' -h db"], "sh -c mysql -p*** *** -h db"),
            (&["app", "sk_live_4eC39HqLyjWDarjtT1zdp7dc"], "app ***"),
            (&["postgres: me app 10.0.0.1(5000) idle"], "postgres: me app 10.0.0.1(5000) idle"),
            (&["redis-server password=hunter2"], "redis-server password=***"),
        ] {
            let got = r(args);
            assert_eq!(got, want);
            assert!(!got.contains("hunter2") && !got.contains("ter2'"), "{got}");
        }
    }

    #[test]
    fn long_lines_are_cut() {
        assert_eq!(r(&["a", &"é ".repeat(600)]).chars().count(), MAX_CHARS);
    }
}

//! Command lines with their secrets masked (`cmdline = "redacted"`, 26 §4.4). A best effort that prefers to hide too
//! much: values after `=`, the argument after a password-like flag, `user:password@`, authorization headers, and long
//! random-looking words and parts of words (tokens, webhook URLs).

const MASK: &str = "***";
/// A command line is one label value; longer ones are cut.
pub const MAX_CHARS: usize = 512;
const SECRET_WORDS: &[&str] =
    &["pass", "pwd", "secret", "token", "key", "auth", "cred", "cookie", "private", "sign", "dsn", "conn", "webhook"];
/// Flags of common tools whose next word is a password or token: `mysql -p`, `curl -u`, `redis-cli -a`,
/// `ldapsearch -w`, `sqlcmd -P`, `k3s agent -t`.
const SECRET_FLAGS: &[&str] = &["-p", "-u", "--user", "-a", "-w", "-P", "-t"];
/// The ones that also take it attached (`mysql -psecret`).
const ATTACHED: &[&str] = &["-p", "-u", "-w", "-P"];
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
                st.hide_next = hides_next(a);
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
            // `Authorization: Bearer <token>`; after a flag that was no secret one (`-t --password x`) comes the next
            self.hide_next = scheme || hides_next(w);
            return MASK.into();
        }
        let w = url(w);
        if base64(&w) {
            return MASK.into();
        }
        if let Some((k, _)) = w.split_once('=') {
            return format!("{}={MASK}", randoms(k));
        }
        let secret = SECRET_WORDS.iter().any(|s| lower.contains(s));
        if let Some((k, v)) = w.split_once(':')
            && secret
            && !w.contains("://")
        {
            self.hide_next = v.is_empty();
            return if v.is_empty() { w.clone() } else { format!("{k}:{MASK}") };
        }
        if hides_next(&w) || BARE_WORDS.contains(&lower.as_str()) {
            self.hide_next = true;
            return w;
        }
        if let Some(flag) = ATTACHED.iter().find(|f| w.starts_with(**f)) {
            return format!("{flag}{MASK}");
        }
        randoms(&w)
    }
}

/// A flag whose value is the next word.
fn hides_next(w: &str) -> bool {
    let lower = w.to_ascii_lowercase();
    w.starts_with('-')
        && !w.contains('=')
        && (SECRET_FLAGS.contains(&w) || SECRET_WORDS.iter().any(|s| lower.contains(s)))
}

/// `scheme://user:password@host` and `user:password@host` (a Go MySQL DSN) without the user and password.
fn url(w: &str) -> String {
    if let Some((scheme, rest)) = w.split_once("://") {
        let end = rest.find('/').unwrap_or(rest.len());
        if let Some(at) = rest[..end].rfind('@') {
            return format!("{scheme}://{MASK}{}", &rest[at..]);
        }
    } else if let Some(at) = w.rfind('@')
        && w[..at].contains(':')
    {
        return format!("{MASK}{}", &w[at..]);
    }
    w.to_string()
}

fn key_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || "_-+".contains(c)
}

/// The word with its random-looking parts masked: a JWT, `K10<hash>::server:<secret>`, the path of a webhook URL.
fn randoms(w: &str) -> String {
    if w.chars().all(key_char) {
        return if random_looking(w) { MASK.into() } else { w.into() };
    }
    let mut out = String::new();
    for piece in w.split_inclusive(|c| !key_char(c)) {
        let part = piece.trim_end_matches(|c| !key_char(c));
        out.push_str(if random_part(part) { MASK } else { part });
        out.push_str(&piece[part.len()..]);
    }
    out
}

/// Stricter than for a whole word, so a path keeps `spring-boot-starter-web-3`: mixed case, one long run without a dash,
/// or a hex id.
fn random_part(w: &str) -> bool {
    let has = |s: &str, f: fn(&u8) -> bool| s.bytes().any(|b| f(&b));
    random_looking(w)
        && ((has(w, u8::is_ascii_uppercase) && has(w, u8::is_ascii_lowercase))
            || w.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-')
            || w.split(['_', '-', '+'])
                .any(|run| run.len() >= 16 && has(run, u8::is_ascii_digit) && has(run, u8::is_ascii_alphabetic)))
}

/// 24 or more base64 characters, `/` and padding included.
fn base64(w: &str) -> bool {
    let w = w.trim_matches(['\'', '"']).trim_end_matches('=');
    let has = |f: fn(&u8) -> bool| w.bytes().any(|b| f(&b));
    w.len() >= 24
        && !w.starts_with(['/', '-'])
        && w.chars().all(|c| key_char(c) || c == '/')
        && has(u8::is_ascii_uppercase)
        && has(u8::is_ascii_lowercase)
        && has(u8::is_ascii_digit)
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
            (&["redis-cli", "-a", "hunter2", "ping"], "redis-cli -a *** ping"),
            (&["ldapsearch", "-w", "hunter2"], "ldapsearch -w ***"),
            (&["sqlcmd", "-U", "sa", "-P", "hunter2"], "sqlcmd -U sa -P ***"),
            (&["sqlcmd", "-Phunter2"], "sqlcmd -P***"),
            (&["app", "-t", "--password", "hunter2", "run"], "app -t *** *** run"),
            (&["sh", "-c", "app -t --password hunter2"], "sh -c app -t *** ***"),
            (&["app", "-dsn", "root:hunter2@tcp(db:3306)/app"], "app -dsn ***"),
            (&["app", "root:hunter2@tcp(db:3306)/app"], "app ***@tcp(db:3306)/app"),
            (&["app", ":hunter2@redis:6379"], "app ***@redis:6379"),
            (&["app", "--webhook", "https://x.example/hunter2"], "app --webhook ***"),
            (
                &["k3s", "agent", "K10ab12cd34ef56ab12cd34ef56ab12::server:9f12ab34cd56ef7890ab12cd34ef"],
                "k3s agent ***::server:***",
            ),
            (
                &[
                    "app",
                    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
                ],
                "app eyJhbGciOiJIUzI1NiJ9.***.***",
            ),
            (&["app", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"], "app ***"),
            (&["app", "c2VjcmV0LXNlY3JldC1zZWNyZXQtMTIzNA=="], "app ***"),
            (
                &["curl", "https://hooks.slack.com/services/T0/B0/a1b2c3d4e5f6a7b8c9d0e1f2"],
                "curl https://hooks.slack.com/services/T0/B0/***",
            ),
            (
                &["curl", "https://api.telegram.org/bot123:AAEhBOweik6ad9r_QXMENQjcrGbqCr4K-bc/sendMessage?chat=1"],
                "curl https://api.telegram.org/bot123:***/sendMessage?chat=***",
            ),
            (
                &["java", "-jar", "/opt/app/spring-boot-starter-web-3.1.jar", "git@github.com:acme/app"],
                "java -jar /opt/app/spring-boot-starter-web-3.1.jar git@github.com:acme/app",
            ),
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

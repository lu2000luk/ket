//! What to do about a failure (#616): the messages say what happened and why, [`fix`] adds the setting or command
//! that solves the usual ones. One table, so every place that prints an error gives the same advice.

/// `(every one of these parts must be in the lowercased message, the fix)`; the first match wins.
const FIXES: &[(&[&str], &str)] = &[
    (
        &["certificate"],
        "use the address the certificate names; for your own CA set ca_file in krm.toml (or KRM_CA_FILE) to its PEM file",
    ),
    (
        &["dns error"],
        "the host of endpoint does not resolve: check its spelling in krm.toml (or KRM_ENDPOINT) and this machine's DNS",
    ),
    (
        &["could not connect"],
        "nothing answers there: check endpoint in krm.toml (or KRM_ENDPOINT), that Ket runs (docker compose ps ket) and \
         that a firewall lets this machine out; KRM keeps measuring and sends the buffered data later",
    ),
    (
        &["timed out"],
        "Ket or the network is slow: check `curl -I <endpoint>` from this machine; KRM retries on its own",
    ),
    (
        &["http 401"],
        "the token was revoked or replaced: create one on the monitor's Token page in Ket and set token in krm.toml (or \
         KRM_TOKEN), then `krm service restart`",
    ),
    (
        &["http 403"],
        "the monitor is disabled, or the enrollment key does not allow this name: check both on the Nodes page in Ket",
    ),
    (&["http 404"], "endpoint is not a Ket server, or one older than this agent: check the address and update Ket"),
    (&["http 413"], "a proxy in front of Ket limits the body size: raise its limit to 4 MB or more"),
    (&["http 426"], "the agent and Ket are too many versions apart: update the older one"),
    (&["http 429"], "Ket limits how often agents send: raise the send interval of the monitor's config in Ket"),
    (&["http 50"], "Ket is stopped, restarting or overloaded: check its health page; KRM retries on its own"),
    (&["plain http://"], "use https://, or set allow_insecure = true in krm.toml for a trusted network"),
    (&["token:"], "copy the token from the monitor's Token page in Ket into token or token_file of krm.toml"),
    (&["no token"], "write the monitor's token (ket_krm_…) into that file; its Token page in Ket creates one"),
    (&["endpoint"], "set endpoint in krm.toml (or KRM_ENDPOINT) to https://<your Ket host>"),
    (&["neither systemd nor openrc"], "run `krm run` under your own supervisor, or `krm docker install`"),
    (&["buffer", "lock"], "another krm uses this buffer: stop it (`krm service stop`) and run this again"),
    (&["no space left"], "free disk space, or lower buffer.max_bytes in the monitor's config in Ket"),
    (
        &["permission denied"],
        "run it as root (sudo) on Linux and macOS or as Administrator on Windows, or make the path writable for this user",
    ),
    (&["access is denied"], "open the terminal as Administrator and run it again"),
    (&["docker"], "check that Docker runs and that this user may use it: `docker ps`"),
    (&["config"], "`krm config validate` names each wrong key; `krm config schema` lists all of them"),
];

/// The fix of a failure, when it is a usual one.
pub fn fix(message: &str) -> Option<&'static str> {
    let m = message.to_lowercase();
    FIXES.iter().find(|(parts, _)| parts.iter().all(|p| m.contains(p))).map(|(_, f)| *f)
}

/// `message` with its fix on a second line.
pub fn with_fix(message: &str) -> String {
    match fix(message) {
        Some(f) => format!("{message}\n  Fix: {f}"),
        None => message.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usual_failures_name_their_fix() {
        for (msg, part) in [
            ("could not connect: tcp connect error: Connection refused (os error 111)", "KRM_ENDPOINT"),
            ("could not connect: dns error: failed to lookup address information", "DNS"),
            ("could not connect: invalid peer certificate: UnknownIssuer", "ca_file"),
            ("HTTP 401: missing or invalid token", "Token page"),
            ("HTTP 503: ingest is shedding load", "health page"),
            ("endpoint: plain http:// is refused unless allow_insecure = true", "allow_insecure"),
            ("/etc/krm/krm.toml: Permission denied (os error 13)", "sudo"),
        ] {
            assert!(fix(msg).is_some_and(|f| f.contains(part)), "{msg}: {:?}", fix(msg));
        }
        assert_eq!(fix("something new"), None);
        assert_eq!(with_fix("something new"), "something new");
    }
}

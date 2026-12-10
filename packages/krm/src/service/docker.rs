//! `krm docker install|uninstall` (26 §11.2): KRM as a container of `ghcr.io/<org>/ket-krm`. The name, endpoint and
//! token reach the container as `KRM_*` variables taken from the `docker` process environment (`-e KRM_TOKEN`
//! without a value), so the token is never on a command line.

/// The image `krm docker install` runs: `KRM_IMAGE` at build time (the release workflow sets
/// `ghcr.io/<org>/ket-krm`), tagged with this version.
pub fn default_image() -> String {
    format!("{}:{}", option_env!("KRM_IMAGE").unwrap_or("ket-krm"), crate::VERSION)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DockerOpts {
    pub image: String,
    pub container: String,
    /// Host PID namespace and network, `/` read-only at `/host` and the Docker socket: the container measures the host.
    pub host_mounts: bool,
}

/// `docker run …` for the options; `env` names the `KRM_*` variables passed through (values come from the process
/// environment).
pub fn run_argv(o: &DockerOpts, env: &[&str]) -> Vec<String> {
    let mut a: Vec<String> = ["docker", "run", "-d", "--name", o.container.as_str(), "--restart", "unless-stopped"]
        .map(String::from)
        .to_vec();
    if o.host_mounts {
        for x in [
            "--pid",
            "host",
            "--network",
            "host",
            "-v",
            "/:/host:ro",
            "-v",
            "/var/run/docker.sock:/var/run/docker.sock:ro",
            "-e",
            "KRM_HOST_ROOT=/host",
        ] {
            a.push(x.into());
        }
    }
    // the buffer and a saved enrollment token outlive a recreated container
    a.extend(["-v".into(), format!("{}:/var/lib/krm", o.container)]);
    for k in env {
        a.extend(["-e".into(), (*k).to_string()]);
    }
    a.push(o.image.clone());
    a
}

pub fn rm_argv(container: &str) -> Vec<String> {
    ["docker", "rm", "-f", container].map(String::from).to_vec()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_mounts_and_env_names_only() {
        let o = DockerOpts { image: "ghcr.io/o/ket-krm:1.0.0".into(), container: "ket-krm".into(), host_mounts: true };
        let a = run_argv(&o, &["KRM_NAME", "KRM_TOKEN"]).join(" ");
        assert_eq!(
            a,
            "docker run -d --name ket-krm --restart unless-stopped --pid host --network host -v /:/host:ro \
             -v /var/run/docker.sock:/var/run/docker.sock:ro -e KRM_HOST_ROOT=/host -v ket-krm:/var/lib/krm \
             -e KRM_NAME -e KRM_TOKEN ghcr.io/o/ket-krm:1.0.0"
        );
    }
}

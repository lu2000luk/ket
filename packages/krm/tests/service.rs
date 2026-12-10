//! Service installers and `krm docker` (26 §11.2, §20): every unit, plist, rc.d and OpenRC script, SCM parameter set
//! and docker command is a golden in `tests/fixtures/service/`. `KRM_BLESS=1 cargo test --test service` rewrites them.

use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use krm::service::docker::{self, DockerOpts};
use krm::service::{self, Credential, Init, InstallOpts, Layout};

fn golden(rel: &str, actual: &str) {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/service").join(rel);
    if std::env::var_os("KRM_BLESS").is_some() {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(&path, actual).unwrap();
        return;
    }
    let want = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("{rel}: {e} (run KRM_BLESS=1 cargo test --test service)"))
        .replace("\r\n", "\n");
    assert!(want == actual, "{rel} is stale: run KRM_BLESS=1 cargo test --test service\n{actual}");
}

fn win_env(k: &str) -> Option<String> {
    match k {
        "ProgramFiles" => Some(r"C:\Program Files".into()),
        "ProgramData" => Some(r"C:\ProgramData".into()),
        _ => None,
    }
}

fn opts(credential: Credential) -> InstallOpts {
    InstallOpts {
        name: Some("web-1".into()),
        endpoint: Some("https://ket.example.com".into()),
        credential,
        run_as: None,
        config: None,
        start: true,
        caps: vec!["CAP_DAC_READ_SEARCH".into(), "CAP_SYS_PTRACE".into()],
        groups: vec!["docker".into()],
        exe: "/tmp/krm".into(),
    }
}

#[test]
fn installer_outputs_match_goldens() {
    for init in Init::ALL {
        let layout = Layout::new(init, &win_env);
        let mut text =
            service::install(init, &layout, &opts(Credential::Token("ket_krm_secret_token_1234".into())), None)
                .unwrap()
                .render();
        text.push('\n');
        text += &service::install(init, &layout, &opts(Credential::Enroll("ket_krm_enroll_key_abcd".into())), None)
            .unwrap()
            .render();
        text.push('\n');
        text += &service::uninstall(init, &layout, None, true).render();
        for action in ["status", "start", "stop", "restart"] {
            text.push('\n');
            text += &service::control(init, &layout, action).unwrap().render();
        }
        assert!(!text.contains("ket_krm_secret_token_1234"), "{}: the token leaked into the plan", init.name());
        golden(&format!("{}.txt", init.name()), &text);
    }
}

#[test]
fn run_as_root_and_custom_config() {
    let layout = Layout::new(Init::Systemd, &win_env);
    let mut o = opts(Credential::Enroll("ket_krm_enroll_key_abcd".into()));
    o.run_as = Some("root".into());
    o.config = Some("/opt/krm/krm.toml".into());
    o.caps.clear();
    o.groups.clear();
    o.start = false;
    golden("systemd-root.txt", &service::install(Init::Systemd, &layout, &o, None).unwrap().render());
}

#[test]
fn docker_command_matches_golden() {
    let o =
        DockerOpts { image: "ghcr.io/example/ket-krm:1.4.0".into(), container: "ket-krm".into(), host_mounts: true };
    let mut text = docker::run_argv(&o, &["KRM_NAME", "KRM_ENDPOINT", "KRM_TOKEN"]).join(" ");
    text.push('\n');
    text += &docker::run_argv(&DockerOpts { host_mounts: false, ..o }, &["KRM_NAME"]).join(" ");
    text.push('\n');
    text += &docker::rm_argv("ket-krm").join(" ");
    text.push('\n');
    golden("docker.txt", &text);
}

fn krm() -> Command {
    let mut c = Command::new(env!("CARGO_BIN_EXE_krm"));
    c.env_remove("KRM_NAME").env_remove("KRM_ENDPOINT").env_remove("KRM_TOKEN");
    c
}

#[test]
fn cli_prints_the_plan_with_the_token_from_stdin() {
    let cfg = std::env::temp_dir().join(format!("krm-svc-{}-absent.toml", std::process::id()));
    let mut child = krm()
        .args(["--config", cfg.to_str().unwrap(), "service", "install", "--init", "systemd", "--print"])
        .args(["--name", "web-1", "--endpoint", "https://ket.example.com", "--token-file", "-", "--start"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"ket_krm_from_stdin_abcd\n").unwrap();
    let out = child.wait_with_output().unwrap();
    let text = String::from_utf8_lossy(&out.stdout).replace("\r\n", "\n");
    assert!(out.status.success(), "{text}");
    assert!(text.starts_with("# krm service install (systemd)\n"));
    assert!(text.contains("  | ExecStart=/usr/local/bin/krm --config "));
    assert!(text.contains("write /var/lib/krm/token (0600)\n  | <secret>\n"));
    assert!(text.contains("run systemctl enable --now krm\n"));
    assert!(!text.contains("ket_krm_from_stdin_abcd"));
    assert!(!cfg.exists(), "--print wrote a file");

    let o = krm().args(["service", "install", "--init", "upstart", "--print"]).output().unwrap();
    assert!(!o.status.success());
    assert!(String::from_utf8_lossy(&o.stderr).contains("unknown init"));
}

#[test]
fn cli_docker_print_masks_the_token() {
    let o = krm()
        .args(["docker", "install", "--print", "--monitor", "web-1", "--endpoint", "https://ket.example.com"])
        .args(["--token", "ket_krm_abcdefghijklmnop", "--image", "img:1", "--host-mounts"])
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&o.stdout).replace("\r\n", "\n");
    assert!(o.status.success(), "{text}");
    assert_eq!(
        text,
        "export KRM_NAME=web-1\nexport KRM_ENDPOINT=https://ket.example.com\nexport KRM_TOKEN=ket_krm_…mnop\n\
         docker run -d --name ket-krm --restart unless-stopped --pid host --network host -v /:/host:ro \
         -v /var/run/docker.sock:/var/run/docker.sock:ro -e KRM_HOST_ROOT=/host -v ket-krm:/var/lib/krm \
         -e KRM_NAME -e KRM_ENDPOINT -e KRM_TOKEN img:1\n"
    );
}

/// `krm run --parent-watch` exits when its stdin closes (Ket's self-monitor supervision, 26 §10.1).
#[test]
fn parent_watch_exits_when_stdin_closes() {
    let cfg = std::env::temp_dir().join(format!("krm-svc-{}-standalone.toml", std::process::id()));
    std::fs::write(&cfg, "name = \"pw-test\"\n").unwrap();
    let mut child = krm()
        .args(["--config", cfg.to_str().unwrap(), "run", "--parent-watch"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    drop(child.stdin.take());
    let deadline = Instant::now() + Duration::from_secs(30);
    let status = loop {
        if let Some(st) = child.try_wait().unwrap() {
            break Some(st);
        }
        if Instant::now() > deadline {
            let _ = child.kill();
            break None;
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    let _ = std::fs::remove_file(&cfg);
    assert!(status.is_some_and(|s| s.success()), "krm did not exit after stdin closed: {status:?}");
}

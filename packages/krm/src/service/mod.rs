//! `krm service install|uninstall|status|start|stop|restart` (26 §11.2): one installer per init system. Each command
//! is a [`Plan`], a list of [`Step`]s built from data only, so `--print` shows exactly what would run, the goldens in
//! `tests/fixtures/service/` pin every unit, plist, rc.d script and SCM parameter set, and [`Plan::execute`] is the
//! only part that touches the machine.

pub mod docker;
#[cfg(windows)]
pub mod winsvc;

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use crate::config::Bootstrap;

/// Init systems KRM installs into.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Init {
    Systemd,
    OpenRc,
    Launchd,
    Windows,
    RcD,
}

impl Init {
    pub const ALL: [Init; 5] = [Init::Systemd, Init::OpenRc, Init::Launchd, Init::Windows, Init::RcD];

    pub fn name(self) -> &'static str {
        match self {
            Init::Systemd => "systemd",
            Init::OpenRc => "openrc",
            Init::Launchd => "launchd",
            Init::Windows => "windows",
            Init::RcD => "rcd",
        }
    }

    pub fn parse(s: &str) -> Result<Self, String> {
        Self::ALL.into_iter().find(|i| i.name() == s).ok_or_else(|| {
            let names: Vec<&str> = Self::ALL.iter().map(|i| i.name()).collect();
            format!("unknown init {s:?} (known: {})", names.join(", "))
        })
    }

    /// The init system of this machine: by OS, and on Linux systemd when it booted the machine, else OpenRC.
    pub fn detect() -> Result<Self, String> {
        if cfg!(windows) {
            Ok(Init::Windows)
        } else if cfg!(target_os = "macos") {
            Ok(Init::Launchd)
        } else if cfg!(target_os = "freebsd") {
            Ok(Init::RcD)
        } else if Path::new("/run/systemd/system").is_dir() {
            Ok(Init::Systemd)
        } else if Path::new("/sbin/openrc-run").exists() {
            Ok(Init::OpenRc)
        } else {
            Err("neither systemd nor OpenRC runs this machine: run `krm run` under your own supervisor".into())
        }
    }
}

/// Where an init system's install puts things.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    pub bin: PathBuf,
    pub config: PathBuf,
    /// Buffer, saved token: the parent of the default buffer directory.
    pub state: PathBuf,
    /// Unit, plist or script (empty for the Windows SCM).
    pub unit: PathBuf,
}

impl Layout {
    /// `env` reads `ProgramFiles` and `ProgramData` for Windows (tests pass fixed values).
    pub fn new(init: Init, env: &dyn Fn(&str) -> Option<String>) -> Self {
        let p = PathBuf::from;
        match init {
            Init::Systemd | Init::OpenRc => Layout {
                bin: p("/usr/local/bin/krm"),
                config: p("/etc/krm/krm.toml"),
                state: p("/var/lib/krm"),
                unit: p(if init == Init::Systemd { "/etc/systemd/system/krm.service" } else { "/etc/init.d/krm" }),
            },
            Init::Launchd => Layout {
                bin: p("/usr/local/bin/krm"),
                config: p("/Library/Application Support/krm/krm.toml"),
                state: p("/Library/Application Support/krm"),
                unit: p("/Library/LaunchDaemons/dev.ket.krm.plist"),
            },
            Init::RcD => Layout {
                bin: p("/usr/local/bin/krm"),
                config: p("/usr/local/etc/krm/krm.toml"),
                state: p("/var/db/krm"),
                unit: p("/usr/local/etc/rc.d/krm"),
            },
            Init::Windows => {
                let files = env("ProgramFiles").unwrap_or_else(|| r"C:\Program Files".into());
                let data = env("ProgramData").unwrap_or_else(|| r"C:\ProgramData".into());
                Layout {
                    bin: p(&format!(r"{files}\krm\krm.exe")),
                    config: p(&format!(r"{data}\krm\krm.toml")),
                    state: p(&format!(r"{data}\krm")),
                    unit: PathBuf::new(),
                }
            }
        }
    }

    fn token(&self, init: Init) -> PathBuf {
        let sep = if init == Init::Windows { '\\' } else { '/' };
        PathBuf::from(format!("{}{sep}token", self.state.display()))
    }
}

/// How the agent authenticates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Credential {
    /// A monitor token: written to `<state>/token` (mode 0600, owned by the service user), `token_file` points there.
    Token(String),
    /// An enrollment key: kept as `token` in krm.toml; the agent saves the minted token to `<state>/token`.
    Enroll(String),
    /// Keep what krm.toml has.
    Keep,
}

#[derive(Debug, Clone)]
pub struct InstallOpts {
    pub name: Option<String>,
    pub endpoint: Option<String>,
    pub credential: Credential,
    /// Service user: `krm` (created when missing) by default, `root` with a warning; on Windows the account
    /// (`NT SERVICE\krm` by default, `LocalSystem` for the system account). macOS defaults to root (26 §11.2:
    /// the GPU and temperature readers need it).
    pub run_as: Option<String>,
    /// krm.toml to write and pass to the service (the init's default otherwise).
    pub config: Option<PathBuf>,
    pub start: bool,
    /// Linux capabilities for systemd's `AmbientCapabilities` (e.g. `CAP_DAC_READ_SEARCH`, `CAP_SYS_PTRACE`).
    pub caps: Vec<String>,
    /// Supplementary groups (e.g. `docker`).
    pub groups: Vec<String>,
    /// The running binary, copied to the layout's `bin`.
    pub exe: PathBuf,
}

/// One action of a plan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Copy the binary into place (skipped when it already runs from there).
    Install {
        from: PathBuf,
        to: PathBuf,
    },
    Mkdir {
        path: PathBuf,
        mode: u32,
    },
    Write {
        path: PathBuf,
        mode: u32,
        contents: String,
        secret: bool,
    },
    /// Run `create` when `check` fails (a missing user).
    Ensure {
        check: Vec<String>,
        create: Vec<String>,
    },
    Run {
        argv: Vec<String>,
        allow_fail: bool,
    },
    Remove {
        path: PathBuf,
    },
    Scm(Scm),
}

/// Windows Service Control Manager actions (run through `windows-service`, printed as parameters elsewhere).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Scm {
    Create(Box<ScmParams>),
    Delete,
    Start,
    Stop,
    Status,
}

/// Every parameter `krm service install` gives the SCM.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScmParams {
    pub name: String,
    pub display_name: String,
    pub description: String,
    pub executable: PathBuf,
    pub arguments: Vec<String>,
    /// `None` = LocalSystem.
    pub account: Option<String>,
    pub start: &'static str,
    pub error_control: &'static str,
    /// Restart delays after the first, second and later failures; the count resets after `reset`.
    pub restarts: Vec<Duration>,
    pub reset: Duration,
    pub sid_type: &'static str,
}

pub const SERVICE_NAME: &str = "krm";
const DISPLAY_NAME: &str = "KetResourceMonitor (krm)";
const DESCRIPTION: &str = "Measures this machine and sends the data to Ket";
pub const LAUNCHD_LABEL: &str = "dev.ket.krm";
/// SYSTEM and Administrators by SID, so the ACL works in every Windows language.
const WIN_ADMINS: [&str; 2] = ["*S-1-5-18:(OI)(CI)F", "*S-1-5-32-544:(OI)(CI)F"];

#[derive(Debug, Clone, Default)]
pub struct Plan {
    pub title: String,
    pub steps: Vec<Step>,
    pub warnings: Vec<String>,
}

fn s(v: &str) -> String {
    v.to_string()
}

fn argv(parts: &[&str]) -> Vec<String> {
    parts.iter().map(|p| s(p)).collect()
}

fn run(parts: &[&str]) -> Step {
    Step::Run { argv: argv(parts), allow_fail: false }
}

fn run_soft(parts: &[&str]) -> Step {
    Step::Run { argv: argv(parts), allow_fail: true }
}

fn path_str(p: &Path) -> String {
    p.display().to_string()
}

/// The directory part of a target path, split on `/` or `\\` whatever OS renders the plan (goldens are the same
/// everywhere).
fn parent(p: &Path) -> PathBuf {
    let s = path_str(p);
    PathBuf::from(s.rfind(['/', '\\']).map_or("", |i| &s[..i]))
}

/// `{{key}}` substitution in the `dist/` templates.
fn render(template: &str, vars: &BTreeMap<&str, String>) -> String {
    let mut out = template.to_string();
    for (k, v) in vars {
        out = out.replace(&format!("{{{{{k}}}}}"), v);
    }
    out
}

const SYSTEMD_UNIT: &str = include_str!("../../dist/krm.service");
const OPENRC_SCRIPT: &str = include_str!("../../dist/krm.openrc");
const LAUNCHD_PLIST: &str = include_str!("../../dist/dev.ket.krm.plist");
const RCD_SCRIPT: &str = include_str!("../../dist/krm.rc");

/// The krm.toml the service reads: `existing` (if any) with the name, endpoint and credential applied.
pub fn bootstrap_for(existing: Option<Bootstrap>, opts: &InstallOpts, token_path: &Path) -> Bootstrap {
    let mut b = existing.unwrap_or_default();
    if let Some(n) = &opts.name {
        b.name = Some(n.clone());
    }
    if let Some(e) = &opts.endpoint {
        b.endpoint = Some(e.clone());
    }
    match &opts.credential {
        Credential::Token(_) => {
            b.token = None;
            b.token_file = Some(token_path.to_path_buf());
        }
        Credential::Enroll(k) => {
            b.token = Some(k.clone());
            b.token_file = None;
        }
        Credential::Keep => {}
    }
    b
}

/// The install plan for `init`. `existing` is the krm.toml already at the config path, if any.
pub fn install(init: Init, layout: &Layout, opts: &InstallOpts, existing: Option<Bootstrap>) -> Result<Plan, String> {
    let config = opts.config.clone().unwrap_or_else(|| layout.config.clone());
    let token_path = layout.token(init);
    let boot = bootstrap_for(existing, opts, &token_path);
    // the token file is written by the plan, so check the bootstrap with the token inline
    let mut check = boot.clone();
    if let Credential::Token(t) = &opts.credential {
        check.token = Some(t.clone());
        check.token_file = None;
    }
    let errs = check.validate();
    if !errs.is_empty() {
        return Err(format!("the service's krm.toml would be invalid:\n  {}", errs.join("\n  ")));
    }
    let toml = toml::to_string_pretty(&boot).map_err(|e| e.to_string())?;
    let mut plan = Plan { title: format!("krm service install ({})", init.name()), ..Default::default() };
    let user = opts.run_as.clone().unwrap_or_else(|| default_user(init).into());
    if matches!(user.as_str(), "root" | "LocalSystem") {
        plan.warnings.push(format!(
            "the service runs as {user}: every collector can read everything; prefer the krm user plus the \
             capabilities or groups a collector reports as permission_denied"
        ));
    }
    if init != Init::Systemd && !opts.caps.is_empty() {
        plan.warnings.push(format!("--cap applies to systemd only; ignored for {}", init.name()));
    }
    plan.steps.push(Step::Install { from: opts.exe.clone(), to: layout.bin.clone() });
    match init {
        Init::Windows => windows_install(&mut plan, layout, opts, &config, &toml, &user),
        _ => unix_install(init, &mut plan, layout, opts, &config, &toml, &user),
    }
    Ok(plan)
}

fn default_user(init: Init) -> &'static str {
    match init {
        Init::Windows => r"NT SERVICE\krm",
        Init::Launchd => "root",
        _ => "krm",
    }
}

fn unix_install(
    init: Init,
    plan: &mut Plan,
    layout: &Layout,
    opts: &InstallOpts,
    config: &Path,
    toml: &str,
    user: &str,
) {
    let root = user == "root";
    let group = if root { if init == Init::Launchd || init == Init::RcD { "wheel" } else { "root" } } else { user };
    if !root {
        let create = match init {
            Init::RcD => {
                argv(&["pw", "useradd", user, "-d", "/nonexistent", "-s", "/usr/sbin/nologin", "-c", "krm agent"])
            }
            // busybox (Alpine): a system group of the same name first, so command_user user:user resolves
            // macOS has no useradd: the admin creates the account (System Settings or dscl)
            Init::Launchd => argv(&["sh", "-c", &format!("echo 'create the user {user} first' >&2; exit 1")]),
            Init::OpenRc => argv(&[
                "sh",
                "-c",
                &format!(
                    "addgroup -S {user} && adduser -S -D -H -h {} -s /sbin/nologin -G {user} {user}",
                    path_str(&layout.state)
                ),
            ]),
            _ => argv(&[
                "useradd",
                "--system",
                "--user-group",
                "--no-create-home",
                "--home-dir",
                &path_str(&layout.state),
                "--shell",
                "/usr/sbin/nologin",
                user,
            ]),
        };
        plan.steps.push(Step::Ensure { check: argv(&["id", "-u", user]), create });
        for g in &opts.groups {
            let add = match init {
                Init::RcD => argv(&["pw", "groupmod", g, "-m", user]),
                Init::OpenRc => argv(&["addgroup", user, g]),
                Init::Launchd => argv(&["dseditgroup", "-o", "edit", "-a", user, "-t", "user", g]),
                _ => argv(&["usermod", "-aG", g, user]),
            };
            plan.steps.push(Step::Run { argv: add, allow_fail: false });
        }
    }
    // macOS keeps krm.toml in the state directory itself
    let config_dir = parent(config);
    let shared = config_dir == layout.state;
    plan.steps.push(if shared {
        Step::Mkdir { path: layout.state.clone(), mode: 0o750 }
    } else {
        Step::Mkdir { path: config_dir, mode: 0o755 }
    });
    plan.steps.push(Step::Write { path: config.to_path_buf(), mode: 0o640, contents: toml.into(), secret: false });
    plan.steps.push(run(&["chown", &format!("root:{group}"), &path_str(config)]));
    if !shared {
        plan.steps.push(Step::Mkdir { path: layout.state.clone(), mode: 0o750 });
    }
    if let Credential::Token(t) = &opts.credential {
        plan.steps.push(Step::Write {
            path: layout.token(init),
            mode: 0o600,
            contents: format!("{t}\n"),
            secret: true,
        });
    }
    plan.steps.push(run(&["chown", "-R", &format!("{user}:{group}"), &path_str(&layout.state)]));

    let mut vars = BTreeMap::from([
        ("bin", path_str(&layout.bin)),
        ("config", path_str(config)),
        ("state", path_str(&layout.state)),
        ("user", user.to_string()),
        ("group", group.to_string()),
    ]);
    let (template, mode) = match init {
        Init::Systemd => {
            let mut extra = String::new();
            if !opts.groups.is_empty() {
                let _ = writeln!(extra, "SupplementaryGroups={}", opts.groups.join(" "));
            }
            if !opts.caps.is_empty() {
                let _ = writeln!(extra, "AmbientCapabilities={}", opts.caps.join(" "));
                let _ = writeln!(extra, "CapabilityBoundingSet={}", opts.caps.join(" "));
            }
            vars.insert("extra", extra);
            (SYSTEMD_UNIT, 0o644)
        }
        Init::OpenRc => (OPENRC_SCRIPT, 0o755),
        Init::Launchd => {
            let extra =
                if root { String::new() } else { format!("\t<key>UserName</key>\n\t<string>{user}</string>\n") };
            vars.insert("extra", extra);
            (LAUNCHD_PLIST, 0o644)
        }
        Init::RcD => (RCD_SCRIPT, 0o755),
        Init::Windows => unreachable!(),
    };
    plan.steps.push(Step::Write { path: layout.unit.clone(), mode, contents: render(template, &vars), secret: false });
    let unit = path_str(&layout.unit);
    let target = format!("system/{LAUNCHD_LABEL}");
    match init {
        Init::Systemd => {
            plan.steps.push(run(&["systemctl", "daemon-reload"]));
            plan.steps.push(if opts.start {
                run(&["systemctl", "enable", "--now", SERVICE_NAME])
            } else {
                run(&["systemctl", "enable", SERVICE_NAME])
            });
        }
        Init::OpenRc => {
            plan.steps.push(run(&["rc-update", "add", SERVICE_NAME, "default"]));
            if opts.start {
                plan.steps.push(run(&["rc-service", SERVICE_NAME, "start"]));
            }
        }
        Init::Launchd => {
            plan.steps.push(run(&["chown", "root:wheel", &unit]));
            plan.steps.push(run(&["launchctl", "enable", &target]));
            if opts.start {
                plan.steps.push(run(&["launchctl", "bootstrap", "system", &unit]));
            }
        }
        Init::RcD => {
            plan.steps.push(run(&["touch", "/var/log/krm.log"]));
            plan.steps.push(run(&["chown", &format!("{user}:{group}"), "/var/log/krm.log"]));
            plan.steps.push(run(&["sysrc", "krm_enable=YES"]));
            if opts.start {
                plan.steps.push(run(&["service", SERVICE_NAME, "start"]));
            }
        }
        Init::Windows => unreachable!(),
    }
}

/// The SCM parameters of the Windows service.
pub fn scm_params(layout: &Layout, config: &Path, account: &str) -> ScmParams {
    ScmParams {
        name: SERVICE_NAME.into(),
        display_name: DISPLAY_NAME.into(),
        description: DESCRIPTION.into(),
        executable: layout.bin.clone(),
        arguments: vec![s("--config"), path_str(config), s("run"), s("--windows-service")],
        account: if account.eq_ignore_ascii_case("LocalSystem") { None } else { Some(account.into()) },
        start: "auto",
        error_control: "normal",
        restarts: vec![Duration::from_secs(5); 3],
        reset: Duration::from_secs(86_400),
        sid_type: "unrestricted",
    }
}

fn windows_install(plan: &mut Plan, layout: &Layout, opts: &InstallOpts, config: &Path, toml: &str, account: &str) {
    let config_dir = parent(config);
    plan.steps.push(Step::Mkdir { path: layout.state.clone(), mode: 0o750 });
    // lock the state directory (buffer, token, krm.toml) to SYSTEM and Administrators before any secret lands in it:
    // ProgramData grants Users read by inheritance
    let state = path_str(&layout.state);
    let mut lock = vec![s("icacls"), state.clone(), s("/inheritance:r"), s("/grant:r")];
    lock.extend(WIN_ADMINS.iter().map(|g| s(g)));
    plan.steps.push(Step::Run { argv: lock, allow_fail: false });
    if config_dir != layout.state {
        plan.steps.push(Step::Mkdir { path: config_dir, mode: 0o755 });
    }
    plan.steps.push(Step::Write { path: config.to_path_buf(), mode: 0o640, contents: toml.into(), secret: false });
    if let Credential::Token(t) = &opts.credential {
        plan.steps.push(Step::Write {
            path: layout.token(Init::Windows),
            mode: 0o600,
            contents: format!("{t}\n"),
            secret: true,
        });
    }
    let params = scm_params(layout, config, account);
    let grantee = params.account.clone();
    plan.steps.push(Step::Scm(Scm::Create(Box::new(params))));
    // the service's virtual account resolves only once the service exists
    if let Some(a) = grantee {
        plan.steps.push(Step::Run {
            argv: vec![s("icacls"), state, s("/grant:r"), format!("{a}:(OI)(CI)M")],
            allow_fail: false,
        });
    }
    if opts.start {
        plan.steps.push(Step::Scm(Scm::Start));
    }
}

/// Stops and removes the service; `purge` also deletes the config and the state directory (buffer, token). Never
/// touches the binary, the user or anything else.
pub fn uninstall(init: Init, layout: &Layout, config: Option<&Path>, purge: bool) -> Plan {
    let mut plan = Plan { title: format!("krm service uninstall ({})", init.name()), ..Default::default() };
    let steps = &mut plan.steps;
    match init {
        Init::Systemd => {
            steps.push(run_soft(&["systemctl", "disable", "--now", SERVICE_NAME]));
            steps.push(Step::Remove { path: layout.unit.clone() });
            steps.push(run(&["systemctl", "daemon-reload"]));
        }
        Init::OpenRc => {
            steps.push(run_soft(&["rc-service", SERVICE_NAME, "stop"]));
            steps.push(run_soft(&["rc-update", "del", SERVICE_NAME, "default"]));
            steps.push(Step::Remove { path: layout.unit.clone() });
        }
        Init::Launchd => {
            steps.push(run_soft(&["launchctl", "bootout", &format!("system/{LAUNCHD_LABEL}")]));
            steps.push(Step::Remove { path: layout.unit.clone() });
        }
        Init::RcD => {
            steps.push(run_soft(&["service", SERVICE_NAME, "onestop"]));
            steps.push(run_soft(&["sysrc", "-x", "krm_enable"]));
            steps.push(Step::Remove { path: layout.unit.clone() });
        }
        Init::Windows => {
            steps.push(Step::Scm(Scm::Stop));
            steps.push(Step::Scm(Scm::Delete));
        }
    }
    if purge {
        let config = config.map(Path::to_path_buf).unwrap_or_else(|| layout.config.clone());
        steps.push(Step::Remove { path: config.clone() });
        // the config's own `krm` directory goes too (never a shared one like /etc)
        let dir = parent(&config);
        if dir != layout.state && path_str(&dir).ends_with("krm") {
            steps.push(Step::Remove { path: dir });
        }
        steps.push(Step::Remove { path: layout.state.clone() });
    }
    plan
}

/// `status`, `start`, `stop` or `restart`.
pub fn control(init: Init, layout: &Layout, action: &str) -> Result<Plan, String> {
    if !matches!(action, "status" | "start" | "stop" | "restart") {
        return Err(format!("unknown action {action:?}"));
    }
    let mut plan = Plan { title: format!("krm service {action} ({})", init.name()), ..Default::default() };
    let target = format!("system/{LAUNCHD_LABEL}");
    let unit = path_str(&layout.unit);
    let step = |v: &[&str]| Step::Run { argv: argv(v), allow_fail: action == "status" };
    plan.steps = match (init, action) {
        (Init::Systemd, "status") => vec![step(&["systemctl", "status", SERVICE_NAME, "--no-pager"])],
        (Init::Systemd, a) => vec![step(&["systemctl", a, SERVICE_NAME])],
        (Init::OpenRc, a) => vec![step(&["rc-service", SERVICE_NAME, a])],
        (Init::RcD, a) => vec![step(&["service", SERVICE_NAME, a])],
        (Init::Launchd, "status") => vec![step(&["launchctl", "print", &target])],
        (Init::Launchd, "start") => vec![step(&["launchctl", "bootstrap", "system", &unit])],
        // KeepAlive would restart a killed daemon: stop unloads it, start loads it again
        (Init::Launchd, "stop") => vec![step(&["launchctl", "bootout", &target])],
        (Init::Launchd, _) => vec![step(&["launchctl", "kickstart", "-k", &target])],
        (Init::Windows, "status") => vec![Step::Scm(Scm::Status)],
        (Init::Windows, "start") => vec![Step::Scm(Scm::Start)],
        (Init::Windows, "stop") => vec![Step::Scm(Scm::Stop)],
        (Init::Windows, _) => vec![Step::Scm(Scm::Stop), Step::Scm(Scm::Start)],
    };
    Ok(plan)
}

impl Plan {
    /// The plan as text (`--print` and the goldens); secrets are masked.
    pub fn render(&self) -> String {
        let mut out = format!("# {}\n", self.title);
        for w in &self.warnings {
            let _ = writeln!(out, "# warning: {w}");
        }
        for step in &self.steps {
            match step {
                Step::Install { from, to } => {
                    let _ = writeln!(out, "install {} -> {}", from.display(), to.display());
                }
                Step::Mkdir { path, mode } => {
                    let _ = writeln!(out, "mkdir {} ({mode:04o})", path.display());
                }
                Step::Write { path, mode, contents, secret } => {
                    let _ = writeln!(out, "write {} ({mode:04o})", path.display());
                    if *secret {
                        out.push_str("  | <secret>\n");
                    } else {
                        for line in contents.lines() {
                            let _ = writeln!(out, "  | {line}");
                        }
                    }
                }
                Step::Ensure { check, create } => {
                    let _ = writeln!(out, "unless `{}`: run {}", check.join(" "), shell(create));
                }
                Step::Run { argv, allow_fail } => {
                    let _ = writeln!(out, "run {}{}", shell(argv), if *allow_fail { " (may fail)" } else { "" });
                }
                Step::Remove { path } => {
                    let _ = writeln!(out, "remove {}", path.display());
                }
                Step::Scm(scm) => out.push_str(&render_scm(scm)),
            }
        }
        out
    }

    /// Runs every step in order; stops at the first failure (except `allow_fail` runs).
    pub fn execute(&self) -> Result<(), String> {
        for w in &self.warnings {
            eprintln!("krm: warning: {w}");
        }
        for step in &self.steps {
            exec(step)?;
        }
        Ok(())
    }
}

fn render_scm(scm: &Scm) -> String {
    match scm {
        Scm::Create(p) => {
            let restarts: Vec<String> = p.restarts.iter().map(|d| format!("restart/{}s", d.as_secs())).collect();
            format!(
                "scm create {}\n  | display_name = {}\n  | description = {}\n  | executable = {}\n  | arguments = {}\n  \
                 | account = {}\n  | start = {}\n  | error_control = {}\n  | failure_actions = {}\n  \
                 | failure_reset = {}s\n  | failure_actions_on_non_crash = true\n  | sid_type = {}\n",
                p.name,
                p.display_name,
                p.description,
                p.executable.display(),
                shell(&p.arguments),
                p.account.as_deref().unwrap_or("LocalSystem"),
                p.start,
                p.error_control,
                restarts.join(", "),
                p.reset.as_secs(),
                p.sid_type,
            )
        }
        Scm::Delete => format!("scm delete {SERVICE_NAME}\n"),
        Scm::Start => format!("scm start {SERVICE_NAME}\n"),
        Scm::Stop => format!("scm stop {SERVICE_NAME} (wait up to 30 s)\n"),
        Scm::Status => format!("scm status {SERVICE_NAME}\n"),
    }
}

/// Quotes an argv for display.
fn shell(argv: &[String]) -> String {
    argv.iter()
        .map(|a| {
            if !a.is_empty() && a.chars().all(|c| c.is_ascii_alphanumeric() || "-_./:=@,+%*()\\".contains(c)) {
                a.clone()
            } else {
                format!("\"{}\"", a.replace('"', "\\\""))
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn status_of(argv: &[String]) -> Result<std::process::ExitStatus, String> {
    std::process::Command::new(&argv[0]).args(&argv[1..]).status().map_err(|e| format!("{}: {e}", argv[0]))
}

fn exec(step: &Step) -> Result<(), String> {
    match step {
        Step::Install { from, to } => {
            let same = match (from.canonicalize(), to.canonicalize()) {
                (Ok(a), Ok(b)) => a == b,
                _ => false,
            };
            if !same {
                if let Some(dir) = to.parent() {
                    std::fs::create_dir_all(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
                }
                std::fs::copy(from, to).map_err(|e| format!("copy to {}: {e}", to.display()))?;
                set_mode(to, 0o755)?;
            }
            Ok(())
        }
        Step::Mkdir { path, mode } => {
            std::fs::create_dir_all(path).map_err(|e| format!("{}: {e}", path.display()))?;
            set_mode(path, *mode)
        }
        Step::Write { path, mode, contents, .. } => write_file(path, *mode, contents),
        Step::Ensure { check, create } => {
            let present = std::process::Command::new(&check[0])
                .args(&check[1..])
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .status()
                .is_ok_and(|s| s.success());
            if present { Ok(()) } else { checked(create) }
        }
        Step::Run { argv, allow_fail } => {
            let r = checked(argv);
            if *allow_fail { Ok(()) } else { r }
        }
        Step::Remove { path } => {
            let r = if path.is_dir() { std::fs::remove_dir_all(path) } else { std::fs::remove_file(path) };
            match r {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(format!("remove {}: {e}", path.display())),
                _ => Ok(()),
            }
        }
        Step::Scm(scm) => scm_exec(scm),
    }
}

fn checked(argv: &[String]) -> Result<(), String> {
    let st = status_of(argv)?;
    if st.success() { Ok(()) } else { Err(format!("`{}` failed ({st})", shell(argv))) }
}

#[cfg(unix)]
fn set_mode(path: &Path, mode: u32) -> Result<(), String> {
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode))
        .map_err(|e| format!("{}: {e}", path.display()))
}

// created with its final mode, and an existing file narrowed before the new contents land
#[cfg(unix)]
fn write_file(path: &Path, mode: u32, contents: &str) -> Result<(), String> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if path.exists() {
        set_mode(path, mode)?;
    }
    std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(mode)
        .open(path)
        .and_then(|mut f| f.write_all(contents.as_bytes()))
        .map_err(|e| format!("{}: {e}", path.display()))
}

#[cfg(not(unix))]
fn write_file(path: &Path, _mode: u32, contents: &str) -> Result<(), String> {
    std::fs::write(path, contents).map_err(|e| format!("{}: {e}", path.display()))
}

// Windows: the state directory's ACL (icacls step) is the boundary, not mode bits
#[cfg(not(unix))]
fn set_mode(_path: &Path, _mode: u32) -> Result<(), String> {
    Ok(())
}

#[cfg(windows)]
fn scm_exec(scm: &Scm) -> Result<(), String> {
    winsvc::exec(scm)
}

#[cfg(not(windows))]
fn scm_exec(_scm: &Scm) -> Result<(), String> {
    Err("the Windows service manager exists only on Windows (use --print to see the plan)".into())
}

/// Reads the token for `--token-file` (`-` or `/dev/stdin` read standard input).
pub fn read_token_file(path: &Path) -> Result<String, String> {
    let raw = if path == Path::new("-") || path == Path::new("/dev/stdin") {
        let mut s = String::new();
        std::io::Read::read_to_string(&mut std::io::stdin(), &mut s).map_err(|e| format!("stdin: {e}"))?;
        s
    } else {
        std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?
    };
    let t = raw.trim().to_string();
    if t.is_empty() { Err(format!("{}: no token", path.display())) } else { Ok(t) }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn write_file_never_widens_the_mode() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("krm-write-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("krm.toml");
        std::fs::write(&path, "old").unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        write_file(&path, 0o640, "new").unwrap();
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o640);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "new");
        let fresh = dir.join("token");
        write_file(&fresh, 0o600, "t").unwrap();
        assert_eq!(std::fs::metadata(&fresh).unwrap().permissions().mode() & 0o777, 0o600);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    fn opts(credential: Credential) -> InstallOpts {
        InstallOpts {
            name: Some("web-1".into()),
            endpoint: Some("https://ket.example.com".into()),
            credential,
            run_as: None,
            config: None,
            start: true,
            caps: vec![],
            groups: vec![],
            exe: "/tmp/krm".into(),
        }
    }

    #[test]
    fn token_goes_to_a_file_and_never_into_the_plan_text() {
        let layout = Layout::new(Init::Systemd, &|_| None);
        let plan = install(Init::Systemd, &layout, &opts(Credential::Token("ket_krm_secret_value_1234".into())), None)
            .unwrap();
        let text = plan.render();
        assert!(!text.contains("ket_krm_secret_value_1234"));
        assert!(text.contains("token_file = \"/var/lib/krm/token\""));
        assert!(plan.steps.iter().any(|s| matches!(s, Step::Write { path, mode: 0o600, secret: true, .. } if path == Path::new("/var/lib/krm/token"))));
    }

    #[test]
    fn enrollment_keeps_the_key_inline_and_writes_no_token_file() {
        let layout = Layout::new(Init::RcD, &|_| None);
        let plan =
            install(Init::RcD, &layout, &opts(Credential::Enroll("ket_krm_enroll_key_abcd".into())), None).unwrap();
        assert!(plan.render().contains("token = \"ket_krm_enroll_key_abcd\""));
        assert!(!plan.steps.iter().any(|s| matches!(s, Step::Write { secret: true, .. })));
    }

    #[test]
    fn an_invalid_bootstrap_is_refused() {
        let layout = Layout::new(Init::Systemd, &|_| None);
        let mut o = opts(Credential::Keep);
        o.endpoint = Some("ftp://nope".into());
        assert!(install(Init::Systemd, &layout, &o, None).unwrap_err().contains("endpoint"));
    }

    #[test]
    fn existing_keys_survive_and_flags_win() {
        let old = Bootstrap { name: Some("old".into()), ca_file: Some("/etc/krm/ca.pem".into()), ..Default::default() };
        let b = bootstrap_for(Some(old), &opts(Credential::Enroll("ket_krm_x".into())), Path::new("/t"));
        assert_eq!(b.name.as_deref(), Some("web-1"));
        assert_eq!(b.ca_file.as_deref(), Some(Path::new("/etc/krm/ca.pem")));
    }

    #[test]
    fn root_warns_and_launchd_defaults_to_root() {
        let layout = Layout::new(Init::Launchd, &|_| None);
        let plan =
            install(Init::Launchd, &layout, &opts(Credential::Enroll("ket_krm_enroll_key_abcd".into())), None).unwrap();
        assert!(plan.warnings.iter().any(|w| w.contains("root")));
        assert!(!plan.render().contains("UserName"));
    }

    #[test]
    fn every_template_placeholder_is_filled() {
        let mut o = opts(Credential::Token("ket_krm_abcdefghijklmnop".into()));
        o.caps = vec!["CAP_DAC_READ_SEARCH".into()];
        o.groups = vec!["docker".into()];
        for init in Init::ALL {
            let layout = Layout::new(init, &|_| None);
            let text = install(init, &layout, &o, None).unwrap().render();
            assert!(!text.contains("{{"), "{}: {text}", init.name());
        }
    }

    #[test]
    fn shell_quotes_spaces() {
        assert_eq!(shell(&argv(&["a", "b c", ""])), "a \"b c\" \"\"");
    }
}

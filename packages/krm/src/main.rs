//! `krm`: the KetResourceMonitor CLI (26 §11.1).

use std::io::{IsTerminal, Read};
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use clap::{Parser, Subcommand};
use krm::config::{self, Bootstrap, Endpoint};
use krm::scheduler::{self, Sink, StdoutSink};
use krm::service::{self, Credential, Init, InstallOpts, Layout, docker};
use krm::{agent, buffer, collect, semconv};

#[derive(Parser)]
#[command(name = "krm", version, about = "KetResourceMonitor: measures this machine and sends it to Ket")]
struct Cli {
    /// Path of krm.toml (default: the OS location; KRM_* variables apply on top)
    #[arg(long, global = true)]
    config: Option<PathBuf>,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Run the agent
    Run {
        /// Exit when stdin closes (KRM supervised by Ket)
        #[arg(long)]
        parent_watch: bool,
        /// Stay in the foreground (the default outside a service manager)
        #[arg(long)]
        foreground: bool,
        /// Run under the Windows service manager (the service `krm service install` registers passes it)
        #[arg(long, hide = true)]
        windows_service: bool,
    },
    /// Install, remove or control KRM as a system service (systemd, OpenRC, launchd, Windows service, rc.d)
    Service {
        #[command(subcommand)]
        cmd: ServiceCmd,
    },
    /// Run KRM as a Docker container
    Docker {
        #[command(subcommand)]
        cmd: DockerCmd,
    },
    /// Show, check or describe the configuration
    Config {
        #[command(subcommand)]
        cmd: ConfigCmd,
    },
    /// Run collectors once and print the points; sends nothing
    Test {
        /// Only this collector
        #[arg(long)]
        collector: Option<String>,
        /// Use the monitor's config from Ket instead of the local one (its commands, scrapes and checks)
        #[arg(long)]
        effective: bool,
    },
    /// Show or empty the offline buffer (while the agent is stopped)
    Buffer {
        #[command(subcommand)]
        cmd: BufferCmd,
    },
    /// Print the metric catalog (catalog.json)
    Catalog,
    /// Print the version, protocol and platform
    Version,
}

#[derive(clap::Args)]
struct InitArgs {
    /// Init system (default: this machine's): systemd, openrc, launchd, windows or rcd
    #[arg(long)]
    init: Option<String>,
    /// Print the plan and change nothing
    #[arg(long)]
    print: bool,
}

#[derive(Subcommand)]
enum ServiceCmd {
    /// Install the service and write its krm.toml (the binary is copied to the system location)
    Install {
        /// Monitor name
        #[arg(long)]
        name: Option<String>,
        /// Ket base URL
        #[arg(long)]
        endpoint: Option<String>,
        /// Monitor token
        #[arg(long, conflicts_with_all = ["token_file", "enroll"])]
        token: Option<String>,
        /// Read the monitor token from a file (`-` or /dev/stdin: standard input)
        #[arg(long, conflicts_with = "enroll")]
        token_file: Option<PathBuf>,
        /// Enrollment key: the first hello creates the monitor and saves its own token
        #[arg(long)]
        enroll: Option<String>,
        /// Service user (default krm, created when missing; root on macOS; NT SERVICE\krm on Windows)
        #[arg(long)]
        run_as: Option<String>,
        /// Linux capability granted through systemd (repeat), e.g. CAP_DAC_READ_SEARCH
        #[arg(long = "cap")]
        caps: Vec<String>,
        /// Supplementary group (repeat), e.g. docker
        #[arg(long = "group")]
        groups: Vec<String>,
        /// Start it now
        #[arg(long)]
        start: bool,
        #[command(flatten)]
        how: InitArgs,
    },
    /// Stop and remove the service
    Uninstall {
        /// Also delete krm.toml, the buffer and the saved token
        #[arg(long)]
        purge: bool,
        /// Do not ask before --purge deletes
        #[arg(long, short)]
        yes: bool,
        #[command(flatten)]
        how: InitArgs,
    },
    /// Show whether the service runs
    Status {
        #[command(flatten)]
        how: InitArgs,
    },
    /// Start the service
    Start {
        #[command(flatten)]
        how: InitArgs,
    },
    /// Stop the service
    Stop {
        #[command(flatten)]
        how: InitArgs,
    },
    /// Restart the service
    Restart {
        #[command(flatten)]
        how: InitArgs,
    },
}

#[derive(Subcommand)]
enum DockerCmd {
    /// Start the ket-krm container (name, endpoint and token from the flags, krm.toml or KRM_*)
    Install {
        #[arg(long)]
        image: Option<String>,
        /// Container name
        #[arg(long, default_value = "ket-krm")]
        name: String,
        /// Monitor name
        #[arg(long)]
        monitor: Option<String>,
        #[arg(long)]
        endpoint: Option<String>,
        #[arg(long, conflicts_with = "token_file")]
        token: Option<String>,
        #[arg(long)]
        token_file: Option<PathBuf>,
        /// Measure the host: host PID namespace and network, / read-only at /host, the Docker socket (`:ro` on a socket
        /// restricts nothing: this gives the container root on the host)
        #[arg(long)]
        host_mounts: bool,
        /// Only print the docker command
        #[arg(long)]
        print: bool,
    },
    /// Remove the container
    Uninstall {
        #[arg(long, default_value = "ket-krm")]
        name: String,
        #[arg(long)]
        print: bool,
    },
}

#[derive(Subcommand)]
enum BufferCmd {
    /// Size, batches, oldest age and drops
    Stats,
    /// Delete every buffered batch
    Clear {
        /// Do not ask
        #[arg(long, short)]
        yes: bool,
    },
}

#[derive(Subcommand)]
enum ConfigCmd {
    /// Print the bootstrap (token masked), or the effective config with the source of every key (fetched from Ket
    /// when an endpoint is set)
    Print {
        #[arg(long)]
        effective: bool,
    },
    /// Check krm.toml, its [standalone] and [overrides]; exit 1 on errors
    Validate { path: Option<PathBuf> },
    /// Print the JSON Schema of the server config
    Schema,
}

fn env(k: &str) -> Option<String> {
    std::env::var(k).ok()
}

fn load(path: Option<&std::path::Path>) -> Result<Bootstrap, String> {
    Bootstrap::load(path, &env)
}

fn pretty(v: &impl serde::Serialize) -> String {
    serde_json::to_string_pretty(v).expect("serializes")
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    let result = match cli.cmd {
        Cmd::Version => {
            let (os, arch) = krm::platform();
            println!("krm {} (protocol {}; {os} {arch})", krm::VERSION, krm::PROTOCOL);
            Ok(())
        }
        Cmd::Catalog => {
            println!("{}", pretty(&semconv::catalog_json()));
            Ok(())
        }
        Cmd::Config { cmd: ConfigCmd::Schema } => {
            println!("{}", pretty(&config::server::schema()));
            Ok(())
        }
        Cmd::Config { cmd: ConfigCmd::Validate { path } } => validate(path.as_deref().or(cli.config.as_deref())),
        Cmd::Config { cmd: ConfigCmd::Print { effective } } => print(cli.config.as_deref(), effective),
        Cmd::Test { collector, effective } => test(cli.config.as_deref(), collector.as_deref(), effective),
        Cmd::Buffer { cmd } => buffer_cmd(cli.config.as_deref(), &cmd),
        Cmd::Run { parent_watch, foreground: _, windows_service } => {
            if windows_service {
                run_windows_service(cli.config)
            } else {
                run(cli.config.as_deref(), parent_watch, None)
            }
        }
        Cmd::Service { cmd } => service_cmd(cli.config.as_deref(), cmd),
        Cmd::Docker { cmd } => docker_cmd(cli.config.as_deref(), cmd),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("krm: {}", krm::hint::with_fix(&e));
            ExitCode::FAILURE
        }
    }
}

fn validate(path: Option<&std::path::Path>) -> Result<(), String> {
    let b = load(path)?;
    let errs = config::validate_all(&b);
    if errs.is_empty() {
        println!("ok");
        Ok(())
    } else {
        Err(format!("{} problem(s):\n  {}", errs.len(), errs.join("\n  ")))
    }
}

fn print(path: Option<&std::path::Path>, effective: bool) -> Result<(), String> {
    let b = load(path)?;
    if !effective {
        print!("{}", b.to_masked_toml());
        return Ok(());
    }
    let (mut cfg, report, label) = match b.endpoint()? {
        Endpoint::Standalone => config::local_effective(&b)?,
        _ => {
            let (cfg, report) = runtime(1)?.block_on(agent::fetch_config(&b))?;
            (cfg, report, "server")
        }
    };
    config::custom::mask(&mut cfg);
    let sources = config::overrides::sources(&cfg, label, &report);
    let mut cfg = serde_json::json!(cfg);
    config::runtimes::mask_secrets(&mut cfg);
    println!("{}", pretty(&serde_json::json!({"config": cfg, "sources": sources, "overrides": report})));
    Ok(())
}

fn runtime(threads: usize) -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_multi_thread().worker_threads(threads).enable_all().build().map_err(|e| e.to_string())
}

/// Asks on a terminal before something is lost; without one (a script) the command itself is the decision.
fn confirm(question: &str) -> Result<(), String> {
    if !std::io::stdin().is_terminal() {
        return Ok(());
    }
    eprint!("{question} [y/N] ");
    let mut line = String::new();
    std::io::stdin().read_line(&mut line).map_err(|e| e.to_string())?;
    if matches!(line.trim(), "y" | "Y" | "yes") { Ok(()) } else { Err("nothing was deleted".into()) }
}

fn buffer_cmd(path: Option<&std::path::Path>, cmd: &BufferCmd) -> Result<(), String> {
    let b = load(path)?;
    let dir = b.buffer_dir.clone().unwrap_or_else(buffer::default_dir);
    let (cfg, _, _) = config::local_effective(&b)?;
    let (mut buf, rec) =
        buffer::Buffer::open(&dir, cfg.buffer).map_err(|e| format!("buffer {}: {e}", dir.display()))?;
    match cmd {
        BufferCmd::Stats => {
            println!("{}", pretty(&serde_json::json!({"stats": buf.stats(scheduler::now_ms()), "recovered": rec})));
        }
        BufferCmd::Clear { yes } => {
            let n = buf.len();
            if n > 0 && !yes {
                confirm(&format!("Delete {n} batches Ket has not received yet? This cannot be undone."))?;
            }
            buf.clear().map_err(|e| e.to_string())?;
            println!("cleared {n} batches");
        }
    }
    Ok(())
}

fn test(path: Option<&std::path::Path>, only: Option<&str>, effective: bool) -> Result<(), String> {
    let b = load(path)?;
    let cfg = match b.endpoint()? {
        Endpoint::Standalone => config::local_effective(&b)?.0,
        _ if effective => runtime(1)?.block_on(agent::fetch_config(&b))?.0,
        _ => config::local_effective(&b)?.0,
    };
    if let Some(name) = only
        && semconv::collector(name).is_none()
    {
        let names: Vec<&str> = semconv::COLLECTORS.iter().map(|c| c.name).collect();
        return Err(format!("unknown collector {name:?} (known: {})", names.join(", ")));
    }
    let host = collect::host::detect(b.host_root.as_deref());
    let (points, results) = scheduler::run_once(&cfg, only, host, Duration::from_secs(1));
    StdoutSink.send(points);
    for (name, r) in results {
        match r {
            Ok(()) => eprintln!("{name}: ok"),
            Err(e) => eprintln!("{name}: {e}"),
        }
    }
    Ok(())
}

fn init_of(how: &InitArgs) -> Result<Init, String> {
    how.init.as_deref().map_or_else(Init::detect, Init::parse)
}

fn finish(plan: &service::Plan, print: bool) -> Result<(), String> {
    if print {
        print!("{}", plan.render());
        Ok(())
    } else {
        plan.execute()
    }
}

fn service_cmd(config: Option<&std::path::Path>, cmd: ServiceCmd) -> Result<(), String> {
    match cmd {
        ServiceCmd::Install { name, endpoint, token, token_file, enroll, run_as, caps, groups, start, how } => {
            let init = init_of(&how)?;
            let layout = Layout::new(init, &env);
            let credential = match (token, token_file, enroll) {
                (Some(t), _, _) => Credential::Token(t.trim().to_string()),
                (_, Some(f), _) => Credential::Token(service::read_token_file(&f)?),
                (_, _, Some(k)) => Credential::Enroll(k.trim().to_string()),
                _ => Credential::Keep,
            };
            let target = config.map(std::path::Path::to_path_buf).unwrap_or_else(|| layout.config.clone());
            // the file only: KRM_* of this shell must not end up in the service's krm.toml
            let existing = match std::fs::read_to_string(&target) {
                Ok(src) => Some(Bootstrap::parse(&src)?),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
                Err(e) => return Err(format!("{}: {e}", target.display())),
            };
            let exe = std::env::current_exe().map_err(|e| e.to_string())?;
            let opts = InstallOpts {
                name,
                endpoint,
                credential,
                run_as,
                config: config.map(std::path::Path::to_path_buf),
                start,
                caps,
                groups,
                exe,
            };
            finish(&service::install(init, &layout, &opts, existing)?, how.print)
        }
        ServiceCmd::Uninstall { purge, yes, how } => {
            if purge && !yes && !how.print {
                confirm("Delete krm.toml, the saved token and the buffered data of this machine too?")?;
            }
            let init = init_of(&how)?;
            finish(&service::uninstall(init, &Layout::new(init, &env), config, purge), how.print)
        }
        ServiceCmd::Status { how } => control(&how, "status"),
        ServiceCmd::Start { how } => control(&how, "start"),
        ServiceCmd::Stop { how } => control(&how, "stop"),
        ServiceCmd::Restart { how } => control(&how, "restart"),
    }
}

fn control(how: &InitArgs, action: &str) -> Result<(), String> {
    let init = init_of(how)?;
    finish(&service::control(init, &Layout::new(init, &env), action)?, how.print)
}

fn docker_cmd(cfg_path: Option<&std::path::Path>, cmd: DockerCmd) -> Result<(), String> {
    let (argv, vars) = match cmd {
        DockerCmd::Install { image, name, monitor, endpoint, token, token_file, host_mounts, print } => {
            let mut b = load(cfg_path)?;
            b.name = monitor.or(b.name);
            b.endpoint = endpoint.or(b.endpoint);
            if let Some(f) = token_file {
                b.token = Some(service::read_token_file(&f)?);
            } else if token.is_some() {
                b.token = token;
            }
            let mut vars: Vec<(&str, String)> = vec![("KRM_NAME", b.monitor_name())];
            if let Some(e) = &b.endpoint {
                vars.push(("KRM_ENDPOINT", e.clone()));
            }
            if let Some(t) = b.token()? {
                vars.push(("KRM_TOKEN", t));
            }
            let opts =
                docker::DockerOpts { image: image.unwrap_or_else(docker::default_image), container: name, host_mounts };
            let names: Vec<&str> = vars.iter().map(|(k, _)| *k).collect();
            let argv = docker::run_argv(&opts, &names);
            if print {
                for (k, v) in &vars {
                    let shown = if *k == "KRM_TOKEN" { config::bootstrap::mask(v) } else { v.clone() };
                    println!("export {k}={shown}");
                }
                println!("{}", argv.join(" "));
                return Ok(());
            }
            (argv, vars)
        }
        DockerCmd::Uninstall { name, print } => {
            let argv = docker::rm_argv(&name);
            if print {
                println!("{}", argv.join(" "));
                return Ok(());
            }
            (argv, vec![])
        }
    };
    let st = std::process::Command::new(&argv[0])
        .args(&argv[1..])
        .envs(vars)
        .status()
        .map_err(|e| format!("docker: {e}"))?;
    if st.success() { Ok(()) } else { Err(format!("docker exited with {st}")) }
}

#[cfg(windows)]
fn run_windows_service(config: Option<PathBuf>) -> Result<(), String> {
    service::winsvc::dispatch(Box::new(move |wait_for_stop| {
        let (stop, shutdown) = tokio::sync::watch::channel(false);
        let stop = Arc::new(stop);
        let s = stop.clone();
        std::thread::spawn(move || {
            wait_for_stop();
            let _ = s.send(true);
        });
        run(config.as_deref(), false, Some((stop, shutdown)))
    }))
}

#[cfg(not(windows))]
fn run_windows_service(_config: Option<PathBuf>) -> Result<(), String> {
    Err("--windows-service works only on Windows".into())
}

/// Readiness and the watchdog for systemd's `Type=notify` (no-ops outside systemd).
#[cfg(target_os = "linux")]
fn notify_systemd() {
    let _ = sd_notify::notify(&[sd_notify::NotifyState::Ready]);
    if let Some(every) = sd_notify::watchdog_enabled() {
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(every / 2);
            loop {
                tick.tick().await;
                let _ = sd_notify::notify(&[sd_notify::NotifyState::Watchdog]);
            }
        });
    }
}

#[cfg(not(target_os = "linux"))]
fn notify_systemd() {}

type Stop = (Arc<tokio::sync::watch::Sender<bool>>, tokio::sync::watch::Receiver<bool>);

fn run(path: Option<&std::path::Path>, parent_watch: bool, external: Option<Stop>) -> Result<(), String> {
    let b = load(path)?;
    let errs = config::validate_all(&b);
    if !errs.is_empty() {
        return Err(format!("invalid configuration:\n  {}", errs.join("\n  ")));
    }
    let (cfg, _, _) = config::local_effective(&b)?;
    let monitor = b.monitor_name();
    let host_name = sysinfo::System::host_name().unwrap_or_else(|_| monitor.clone());
    let rt = runtime(cfg.agent.worker_threads.into())?;
    let result = rt.block_on(async move {
        let (stop, shutdown) = external.unwrap_or_else(|| {
            let (stop, shutdown) = tokio::sync::watch::channel(false);
            (Arc::new(stop), shutdown)
        });
        if parent_watch {
            let stop = stop.clone();
            std::thread::spawn(move || {
                let mut sink = [0u8; 256];
                let mut stdin = std::io::stdin();
                while matches!(stdin.read(&mut sink), Ok(n) if n > 0) {}
                let _ = stop.send(true);
            });
        }
        {
            let stop = stop.clone();
            tokio::spawn(async move {
                let _ = tokio::signal::ctrl_c().await;
                let _ = stop.send(true);
            });
        }
        // service managers stop with SIGTERM
        #[cfg(unix)]
        {
            let stop = stop.clone();
            if let Ok(mut term) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
                tokio::spawn(async move {
                    term.recv().await;
                    let _ = stop.send(true);
                });
            }
        }
        notify_systemd();
        let host = collect::host::detect(b.host_root.as_deref());
        let opts = agent::Options::new(&b, host, host_name);
        eprintln!("krm {}: monitor {monitor}", krm::VERSION);
        agent::run(b, opts, shutdown).await
    });
    // dropping the runtime would wait for a read that hangs
    rt.shutdown_timeout(Duration::from_secs(1));
    result
}

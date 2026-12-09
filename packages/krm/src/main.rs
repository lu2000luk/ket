//! `krm`: the KetResourceMonitor CLI (26 §11.1).

use std::io::Read;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use clap::{Parser, Subcommand};
use krm::config::{self, Bootstrap, Endpoint};
use krm::scheduler::{self, Sink, StdoutSink};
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

#[derive(Subcommand)]
enum BufferCmd {
    /// Size, batches, oldest age and drops
    Stats,
    /// Delete every buffered batch
    Clear,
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
        Cmd::Test { collector } => test(cli.config.as_deref(), collector.as_deref()),
        Cmd::Buffer { cmd } => buffer_cmd(cli.config.as_deref(), &cmd),
        Cmd::Run { parent_watch, foreground: _ } => run(cli.config.as_deref(), parent_watch),
    };
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("krm: {e}");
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
    let (cfg, report, label) = match b.endpoint()? {
        Endpoint::Standalone => config::local_effective(&b)?,
        _ => {
            let (cfg, report) = runtime(1)?.block_on(agent::fetch_config(&b))?;
            (cfg, report, "server")
        }
    };
    let sources = config::overrides::sources(&cfg, label, &report);
    println!("{}", pretty(&serde_json::json!({"config": cfg, "sources": sources, "overrides": report})));
    Ok(())
}

fn runtime(threads: usize) -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_multi_thread().worker_threads(threads).enable_all().build().map_err(|e| e.to_string())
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
        BufferCmd::Clear => {
            let n = buf.len();
            buf.clear().map_err(|e| e.to_string())?;
            println!("cleared {n} batches");
        }
    }
    Ok(())
}

fn test(path: Option<&std::path::Path>, only: Option<&str>) -> Result<(), String> {
    let b = load(path)?;
    let (cfg, _, _) = config::local_effective(&b)?;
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

fn run(path: Option<&std::path::Path>, parent_watch: bool) -> Result<(), String> {
    let b = load(path)?;
    let errs = config::validate_all(&b);
    if !errs.is_empty() {
        return Err(format!("invalid configuration:\n  {}", errs.join("\n  ")));
    }
    let (cfg, _, _) = config::local_effective(&b)?;
    let monitor = b.monitor_name();
    let host_name = sysinfo::System::host_name().unwrap_or_else(|_| monitor.clone());
    let rt = runtime(cfg.agent.worker_threads.into())?;
    rt.block_on(async move {
        let (stop, shutdown) = tokio::sync::watch::channel(false);
        let stop = Arc::new(stop);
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
        let host = collect::host::detect(b.host_root.as_deref());
        let opts = agent::Options::new(&b, host, host_name);
        eprintln!("krm {}: monitor {monitor}", krm::VERSION);
        agent::run(b, opts, shutdown).await
    })
}

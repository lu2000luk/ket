//! Exec commands against real processes (26 §7.1): timeouts kill the whole tree, and KRM's own variables stay out. One
//! test in its own binary, because it changes the environment.

use std::time::{Duration, Instant};

use krm::config::custom::ExecCommand;
use krm::custom::{Run, exec};
use serde_json::{Value, json};

/// `sh -c` on Unix, `cmd /c` on Windows.
fn shell(unix: &str, windows: &str) -> Value {
    if cfg!(windows) { json!(["cmd", "/d", "/s", "/c", windows]) } else { json!(["sh", "-c", unix]) }
}

fn command(command: Value, extra: Value) -> ExecCommand {
    let mut o = json!({"name": "t", "command": command, "allow_root": true, "labels": {"team": "a"}});
    o.as_object_mut().unwrap().extend(extra.as_object().unwrap().clone());
    serde_json::from_value(o).unwrap()
}

fn value(r: &Run, name: &str) -> Option<f64> {
    r.samples.iter().find(|s| s.name == name).map(|s| s.value)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn commands() {
    // SAFETY: this binary has one test and nothing reads the environment yet
    unsafe { std::env::set_var("KRM_TOKEN", "secret") };
    let long = Duration::from_secs(20);

    let r = exec::run(&command(shell("echo 42", "echo 42"), json!({})), long).await;
    assert_eq!(r.error, None);
    assert_eq!((value(&r, "krm.exec.up"), value(&r, "krm.exec.value")), (Some(1.0), Some(42.0)));
    let labels = &r.samples[0].labels;
    assert!(labels.contains(&("exec".into(), "t".into())) && labels.contains(&("team".into(), "a".into())));

    let r = exec::run(&command(shell("echo broken >&2; exit 3", "echo broken>&2& exit 3"), json!({})), long).await;
    assert_eq!(r.error.as_deref(), Some("exit 3: broken"));
    assert_eq!((value(&r, "krm.exec.up"), value(&r, "krm.exec.exit_code")), (Some(0.0), Some(3.0)));

    let vars = shell("echo \"[$KRM_TOKEN] [$MINE]\" >&2; exit 1", "echo [%KRM_TOKEN%] [%MINE%]>&2& exit 1");
    let r = exec::run(&command(vars, json!({"env": {"MINE": "yes"}})), long).await;
    let e = r.error.unwrap();
    assert!(!e.contains("secret") && e.contains("[yes]"), "{e}");

    let r = exec::run(&command(json!(["krm-no-such-program"]), json!({})), long).await;
    assert!(r.error.unwrap().contains("not found"));
    let big = shell("head -c 5000 /dev/zero", "for /L %i in (1,1,500) do @echo 0123456789");
    let r = exec::run(&command(big, json!({"max_output_bytes": 1000})), long).await;
    assert!(r.error.unwrap().contains("max_output_bytes"));

    // a child of the command keeps writing to a file: after the timeout it must have stopped too
    let beat = std::env::temp_dir().join(format!("krm-beat-{:x}", krm::proto::random_u64()));
    let f = beat.display();
    let tree = if cfg!(windows) {
        let forever = format!("for /L %i in (1,1,1000) do @(echo x>>{f}& ping -n 2 127.0.0.1 >nul)");
        json!(["cmd", "/d", "/c", "cmd", "/d", "/c", forever])
    } else {
        json!(["sh", "-c", format!("sh -c 'while :; do echo x >> {f}; sleep 0.1; done'; true")])
    };
    let started = Instant::now();
    let r = exec::run(&command(tree, json!({})), Duration::from_millis(1500)).await;
    assert!(started.elapsed() < Duration::from_secs(5));
    assert!(r.error.as_deref().unwrap().contains("timeout"), "{:?}", r.error);
    assert_eq!((value(&r, "krm.exec.up"), value(&r, "krm.exec.exit_code")), (Some(0.0), None));
    tokio::time::sleep(Duration::from_millis(300)).await;
    let size = || std::fs::metadata(&beat).unwrap().len();
    let before = size();
    assert!(before > 0, "the child ran");
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert_eq!(size(), before, "the child was killed with its parent");
    std::fs::remove_file(&beat).unwrap();

    #[cfg(unix)]
    {
        let r = exec::run(&command(json!(["id", "-u"]), json!({"run_as": "krm-nobody-here"})), long).await;
        assert!(r.error.unwrap().contains("no such user"));
        // SAFETY: a plain syscall
        if unsafe { libc::geteuid() } == 0 {
            let r = exec::run(&command(json!(["id", "-u"]), json!({"allow_root": false})), long).await;
            assert!(r.error.unwrap().contains("KRM runs as root"));
            let r =
                exec::run(&command(json!(["id", "-u"]), json!({"run_as": "nobody", "allow_root": false})), long).await;
            assert!(value(&r, "krm.exec.value").unwrap() > 0.0, "{:?}", r.error);
        }
    }
}

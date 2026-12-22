# krm

KetResourceMonitor, the Rust agent that measures a machine and sends the data to Ket (docs/plan/26). This is a Cargo crate, not a pnpm package.

```sh
cargo test                            # fixture suites: Linux /proc trees, FreeBSD sysctl dumps, recorded macOS/Windows
cargo run -- test                     # run the collectors once on this machine and print the points
cargo run -- config schema            # JSON Schema of the server config
cargo run -- buffer stats             # the offline buffer (while the agent is stopped)
cargo test --test custom --test exec  # scrapes, checks, log tailing, the local OTLP receiver and commands against fakes
cargo test --test transport           # transport against the fake agent API and fake OTLP collector
KRM_BLESS=1 cargo test --test goldens # regenerate catalog.json, config.schema.json and the series-hash and transport goldens
KRM_BLESS=1 cargo test --test service # regenerate the installer goldens (tests/fixtures/service)
cargo run -- service install --print --init systemd --name web-1 --endpoint https://ket.example.com --enroll ket_krm_…
cargo run -- docker install --print --host-mounts
```

`proto/krm.proto` is the native protocol (26 §8.2); `src/proto.rs` mirrors it by hand, so no `protoc` is needed.

`krm.toml` (or `KRM_NAME`, `KRM_ENDPOINT`, `KRM_TOKEN`, …) bootstraps the agent. Ket holds the rest of the config and pushes it (26 §5). `krm test --effective` runs what Ket configured once and prints it.

Commands, scrapes, checks, logs and the local OTLP receiver (26 §7) are in `src/custom`, `src/logs` and `src/otlp_local.rs`; `docs/hosting/krm/custom-collection.md` is their guide.

`krm service install|uninstall|status|start|stop|restart` installs KRM as a systemd, OpenRC, launchd, Windows or rc.d service, and `krm docker install|uninstall` runs it as a container (26 §11.2). `--print` shows what would change. `uninstall --purge` and `buffer clear` delete data that is only on this machine, so they ask first; `--yes` answers for a script. `dist/` holds the unit, script and plist templates and the image's Dockerfile. Releases come from the manual `.github/workflows/krm.yml` (26 §11.4).

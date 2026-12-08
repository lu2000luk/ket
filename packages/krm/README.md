# krm

KetResourceMonitor, the Rust agent that measures a machine and sends the data to Ket (docs/plan/26). This is a Cargo crate, not a pnpm package.

```sh
cargo test                            # fixture suites: Linux /proc trees, FreeBSD sysctl dumps, recorded macOS/Windows
cargo run -- test                     # run the collectors once on this machine and print the points
cargo run -- config schema            # JSON Schema of the server config
KRM_BLESS=1 cargo test --test goldens # regenerate catalog.json, config.schema.json and the series-hash goldens
```

`krm.toml` (or `KRM_NAME`, `KRM_ENDPOINT`, `KRM_TOKEN`, …) bootstraps the agent. Ket holds the rest of the config and pushes it (26 §5).

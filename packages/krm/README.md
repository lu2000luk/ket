# krm

KetResourceMonitor, the Rust agent that measures a machine and sends the data to Ket (docs/plan/26). This is a Cargo crate, not a pnpm package.

```sh
cargo test                            # fixture suites: Linux /proc trees, FreeBSD sysctl dumps, recorded macOS/Windows
cargo run -- test                     # run the collectors once on this machine and print the points
cargo run -- config schema            # JSON Schema of the server config
cargo run -- buffer stats             # the offline buffer (while the agent is stopped)
cargo test --test transport           # transport against the fake agent API and fake OTLP collector
KRM_BLESS=1 cargo test --test goldens # regenerate catalog.json, config.schema.json and the series-hash and transport goldens
```

`proto/krm.proto` is the native protocol (26 §8.2); `src/proto.rs` mirrors it by hand, so no `protoc` is needed.

`krm.toml` (or `KRM_NAME`, `KRM_ENDPOINT`, `KRM_TOKEN`, …) bootstraps the agent. Ket holds the rest of the config and pushes it (26 §5).

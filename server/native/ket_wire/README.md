# ket_wire

Rust NIF (rustler) that decodes KPK v1 bodies (docs/plan/02-ingestion-and-data-model.md §4) for `Ket.Wire.Native`. `mix compile` builds it. Framing and decompression stay in Elixir (`Ket.Wire`).

- `src/reader.rs`: primitive encodings (§4.2). `src/json.rs`: value tags and JSON projection (§4.5). `src/lib.rs`: sections, tables, event records, derived uuids (§4.4–4.9). `src/nif.rs`: term construction (§4.14).
- The `nif` feature (default) links rustler. The fuzz crate builds without it.

Checks, run from this directory (on Windows, run them inside the `ket-dev` image that `scripts/dmix` uses):

```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
# fuzz: cargo-fuzz 0.13.2; RUSTC_BOOTSTRAP=1 lets the pinned stable toolchain take -Z flags
mkdir -p fuzz/corpus/decode_body && RUSTC_BOOTSTRAP=1 cargo fuzz run decode_body fuzz/corpus/decode_body fuzz/seeds -- \
  -dict=fuzz/decode_body.dict -max_total_time=300
```

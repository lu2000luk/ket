# ket_wire

Rust NIF (rustler) that decodes KPK v1 bodies (docs/plan/02-ingestion-and-data-model.md §4) for `Ket.Wire.Native`. `mix compile` builds it. Framing and decompression stay in Elixir (`Ket.Wire`).

The byte spec is `packages/wire/SPEC.md`. The golden vectors in `packages/wire/vectors` run through this NIF in `test/ket/wire_test.exs`.

- `src/reader.rs`: primitive encodings (§4.2). `src/json.rs`: value tags and JSON projection (§4.5). `src/lib.rs`: sections (including `SDK_STATS` and `IDENTITY`), tables, event records, derived uuids (§4.4–4.9). `src/crc.rs`: CRC-32C for the `CRC` flag. `src/frame.rs`: the frame header for codec none (fuzzing and tests; the edge parses headers in Elixir). `src/nif.rs`: term construction (§4.14).
- The `nif` feature (default) links rustler. The fuzz crate builds without it.

Checks, run from this directory (on Windows, run them inside the `ket-dev` image that `scripts/dmix` uses):

```sh
cargo fmt --check && cargo clippy --all-targets -- -D warnings && cargo test
# fuzz: cargo-fuzz 0.13.2; RUSTC_BOOTSTRAP=1 lets the pinned stable toolchain take -Z flags
for t in decode_body decode_frame; do mkdir -p fuzz/corpus/$t && RUSTC_BOOTSTRAP=1 cargo fuzz run $t fuzz/corpus/$t \
  fuzz/seeds ../../../packages/wire/vectors -- -dict=fuzz/$t.dict -max_total_time=300; done
```

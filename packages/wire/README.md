# @ket/wire

KPK v1, Ket's packed ingest format: the byte spec ([SPEC.md](SPEC.md)), the SDK contract ([SDK_SPEC.md](SDK_SPEC.md)), the TypeScript encoder used by the JS SDKs (`src/index.ts`, zero dependencies), a test-only reference decoder (`@ket/wire/decode`) and the language-neutral golden vectors (`vectors/`, format in SDK_SPEC.md §5). The server decoder is the `ket_wire` Rust NIF (`server/native/ket_wire`).

`pnpm --filter @ket/wire test` runs the vectors; `pnpm --filter @ket/wire gen-vectors` regenerates them.

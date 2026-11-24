Symbolication fixtures (06 §2.5, #86). All are Ket's own work (AGPL-3.0, like the repo); none is copied from
another project.

| File | Format | Made by |
|---|---|---|
| `coupon.min.js`, `coupon.min.js.map` | minified JS + source map (with `sourcesContent`) | `esbuild 0.28.2 --minify --sourcemap` of `src/coupon.ts` |
| `crash.dsym` | Mach-O arm64 dSYM DWARF companion | clang + ld64.lld + llvm dsymutil of `src/crash.c` |
| `crash.elf` | ELF x86_64 with DWARF and a GNU build id | gcc of `src/crash.c` |
| `crash.sym` | Breakpad text symbols | hand-written |
| `mapping.txt` | ProGuard / R8 mapping (with an inlined frame) | hand-written |

Regenerate the binary ones with `gen.sh` (see its header). The golden expectations live in `../golden.rs`; the
server's tests (`server/test/ket/crashes/symbolizer_test.exs`) use the same files.

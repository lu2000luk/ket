# Spike S-D1: generated docs (roadmap #18)

S-D1 has no definition in `docs/plan/*`; the roadmap row says "docs gen". The question taken from 01 §3.4/§11 and 07 §7: **can the script API reference be generated from `@ket/script-types` as committed markdown that survives the `docs` CI job** (regenerate, `git diff --exit-code docs/reference`; files <= 100 KB; fenced blocks keep language tags; relative links resolve)? 07 §7 names TypeDoc for this.

## Pick

TypeDoc 0.28.20 + `typedoc-plugin-markdown` 4.14.1, run through TypeScript **6.0.3**, not the repo's TypeScript 7.0.2.

## Evidence (run now: `node scripts/spikes/s-d1/run.mjs`)

Fixture `scripts/spikes/s-d1/index.d.ts` is shaped like 03 §15 (callable registry, literal-union alias, readonly context, hook object with a `.background` variant, a class, `@example` and `@throws` tags).

| Check | Result |
|---|---|
| Two runs byte-identical (needed for `git diff --exit-code`) | yes |
| Files / total size / largest file | 9 files, 3.3 kB, 0.7 kB (limit 100 kB) |
| Fenced blocks without a language | 0 |
| Broken relative `.md` links | 0 |
| Doc comments, `@example`, `@throws` kept | yes |
| Callable signature `ModelRegistry(alias)` rendered | yes |
| Generation time | about 1.2 s per run, a number only (cold start of the fixture) |

Settings that made it deterministic and CI-friendly: `--readme none --hidePageHeader --hideBreadcrumbs --entryFileName index --disableSources` (no absolute paths or git revisions in the output).

## Finding that matters

TypeDoc 0.28.20 supports TypeScript up to 6.0.x. The repo pins TypeScript 7.0.2, which has no JavaScript compiler API, and TypeDoc crashes on load (`Cannot read properties of undefined (reading 'PropertyDeclaration')`). The generator therefore needs its own `typescript@6.0.3` devDependency at the repo root (done here; `apps/web` keeps 7.0.2), and `@ket/script-types` must stay parseable by TS 6.0. When TypeDoc gains TS 7 support, drop the extra dependency.

## Not verified

- REST references from OpenAPI (one file per Op) and MCP references from `Ket.Ops.Catalog` have no inputs yet; those are Elixir/OpenAPI generators, not TypeDoc, and are outside this experiment.
- The real `@ket/script-types` size (the 100 KB file limit and the 5 MB `llms-full.txt` limit depend on it). The default output strategy already writes one file per declaration (9 files for the fixture), which is what keeps a large API under the per-file limit; untested at real size.

## Fallback

If the TS 6 requirement becomes a burden, generate from a hand-written serializer over the TS 7 native API or from the `.d.ts` via `@microsoft/api-extractor` JSON; neither was tried.

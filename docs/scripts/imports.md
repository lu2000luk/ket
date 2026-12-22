# npm packages and files

Scripts can import npm packages and split code across files. Ket resolves packages when it builds a version and
pins them, so a deployed version never changes under you.

```ts nocheck imports an npm package the snippet checker cannot resolve
import { z } from "zod";
import { formatOrder } from "./format.ts";

const Order = z.object({ id: z.string(), total: z.number() });

events.event("order_paid").trigger.background = async (ctx) => {
  const order = Order.parse(ctx.event.props);
  ctx.log.info(formatOrder(order.id, order.total));
};
```

## npm packages

Any package works. A bare import such as `import { z } from "zod"` is resolved through [esm.sh](https://esm.sh),
which serves npm packages as ES modules.

1. **Version range.** Ket takes the range from the `dependencies` of a `package.json` next to the script, else
   `latest`.
2. **Lock.** If the previous version of the script (or the lock you upload) already pinned the package, and that
   pin still satisfies the range, Ket reuses it. A rebuild never upgrades a package by itself.
3. **Fetch.** Ket downloads the package and every module it imports, records each file's SHA-256 and stores the
   files in its own cache. Other scripts and later rebuilds read the cache instead of the network.
4. **Bundle.** esbuild bundles your files and the pinned modules into one module.

The version page lists the result under **Pinned npm imports**: each package and its exact version.

```json
{
  "dependencies": {
    "zod": "^4.1.0",
    "date-fns": "4.1.0"
  }
}
```

To pick up newer versions inside your ranges, build with `update_deps: true`
([`script_versions.create`](../reference/api/scripts/script_versions.create.md)) or
`ket scripts push --update-deps`. Without it, the lock wins.

### Limits

| | Limit |
|---|---|
| Files fetched per build | 500 |
| Bytes fetched per build | 20 MB |
| Resolve time per build | 30 s |
| Bundle | 10 MB (source map 20 MB) |

A package that esm.sh cannot serve, or a build over these limits, fails the version with a diagnostic naming the
package. Deploys of versions that already built are never affected: their modules are in Ket's storage.

### Built-in modules

- `node:*` imports (`node:buffer`, `node:crypto`, …) are left to workerd's Node.js compatibility layer; Ket
  turns it on for versions that import one.
- `cloudflare:*` imports stay external and resolve inside workerd.

### Air-gapped installs

Point [`KET_ESM_URL`](../reference/env-vars.md#ket_esm_url) at a self-hosted esm.sh. The server and the CLI both
read it. A locked rebuild needs no network at all: every file is read from the cache and checked against its
SHA-256.

### Types

The build type-checks your code against the script API. npm packages type-check as `any` there, so a wrong call
into a package is caught at run time, not at build time. The dashboard editor loads the packages' published
`.d.ts` files for the pinned versions ([`script_versions.npm_types`](../reference/api/scripts/script_versions.npm_types.md)),
so you still get completion and errors while editing. Locally, install the packages with npm and your editor
uses `node_modules`.

Type errors are warnings, attached to the version when the check finishes, unless the project requires a clean
type-check.

## Several files

A script is one entry file plus any other files it imports.

| Where | Layout |
|---|---|
| Dashboard editor | **Files → Add file**; the entry is `index.ts` |
| `ket` CLI | `scripts/<slug>.ts` (one file) or `scripts/<slug>/index.ts` with its other files beside it |
| Git repository | `scripts/<slug>/index.ts` with its files, an optional `package.json` and `script.json` |

```text
ket/scripts/
  welcome.ts              a one-file script, slug "welcome"
  billing/
    index.ts              the entry of the script "billing"
    format.ts             imported as "./format.ts"
    plans.json            imported as "./plans.json"
    package.json          npm ranges for this script
    index.test.ts         a test: never uploaded
```

Rules for the files of one version:

- Paths are relative, made of `[A-Za-z0-9_.-]` segments.
- Extensions: `.ts`, `.js`, `.mts`, `.mjs`, `.tsx`, `.jsx` and `.json`.
- At most 200 files and 1 MB of your own source together.
- `*.test.ts` files and `.d.ts` files are not uploaded by the CLI.

In the git repository, `script.json` may name the script (`name`), its `runtime` (`js`, `elixir` or `external`) and its
`entry` file. See [Deploy with git](git.md#repository-layout).

## Code that runs at import

Ket loads every new version once in a sandbox to read which hooks it registers. Module scope must therefore be
cheap and quiet:

- No top-level `await`.
- No network or bridge calls at module scope: do that inside a handler.
- The load has 2 seconds. A package that does heavy work when imported fails the build.

Module-level variables live as long as the isolate. Use them for caches you can lose, never for state that must
survive: a redeploy, a restart or another node starts from scratch. Keep state in the
[User Store](context-and-effects.md) or a [connector](../admin/connectors.md).

## Next

- [Write a script](writing.md): the editor and the CLI layout.
- [Limits](limits.md): sizes and deadlines.

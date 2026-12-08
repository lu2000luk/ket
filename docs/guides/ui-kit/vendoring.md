# Vendoring more packages

UIs ship to end users, so their libraries are a fixed, pinned list inside the Ket image. Compiles never touch the
network and there is no CDN at runtime.

| Package | Version | Licence | Use |
|---|---|---|---|
| `preact` (`/hooks`, `/compat`, `/jsx-runtime`) | 11.2.0 | MIT | default runtime; `react` and `react-dom` imports alias to `preact/compat` |
| `react`, `react-dom` | 19.3.1 | MIT | opt-in runtime (`"runtime": "react"`) |
| `motion` | 14.14.0 | MIT | `motion/mini` and `animate` on both runtimes; `motion/react` with runtime `react` |
| `tailwindcss` (standalone binary) | 4.3.5 | MIT | utility CSS, compiled per item |
| `lucide-react` | 1.77.0 | ISC | icons |
| `clsx` | 2.1.1 | MIT | class names |
| `react-email` | 6.11.14 | MIT | email components |
| `@react-email/render` | 2.3.1 | MIT | email rendering on the server |
| `@ket/ui-kit` | the Ket version | AGPL-3.0 | the kit runtime and types ([reference](../../reference/ui-kit/ui-kit-api.md)) |

The image keeps them under `KET_UI_VENDOR_DIR` (default `/opt/ket/ui-vendor`) with a lock of every file's sha256.
The compiler checks the lock once per node; a missing or changed file fails every compile with `ui_tool_missing`
naming it. Other self-hosting variables: `KET_TAILWIND_BIN`, `KET_UI_COMPILE_CONCURRENCY` (compiles at once per
node, default 2; others queue up to 120 s, then fail with `ui_busy`) and `KET_UI_NPM_REGISTRY`.

An import outside the list is a compile error, `ui_import_not_allowed`: ask an instance admin to vendor the package.

## Adding a package

ui_kit.vendor_add (`instance:admin`, `POST /api/v1/orgs/<org_id>/ui-kit/vendor`, audited) with
`{package, version}`:

- Ket downloads the npm tarball once from `KET_UI_NPM_REGISTRY` (20 MB cap) and checks the registry's `integrity`.
- It refuses install scripts (`install`, `preinstall`, `postinstall`), `gypfile`, native files (`.node`,
  `binding.gyp`), absolute or `..` paths, more than 5 000 files and more than 64 MB unpacked.
- The tarball is stored in Ket's object storage and listed for every project of the instance. A version is pinned
  for good; a new version is a new entry, and compiles use the most recently vendored version of a name.
- Dependencies are **not** resolved for you: the answer lists the `missing` ones, which you vendor one by one.

ui_kit.vendor_list (`ui:read`) pages the full list (`@ket/ui-kit`, the image pins, the admin packages) with
versions, licences, the lock's sha and `vendor_error` when the vendor directory is broken.

Check a package's licence before vendoring it: UI code ships to your users' browsers.

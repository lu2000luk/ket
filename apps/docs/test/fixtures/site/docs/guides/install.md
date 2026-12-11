<!-- ket: aliases=guides/setup.md order=2 -->
# Install Ket

Install it with Docker, see [hosting](hosting/README.md) and [a tip](callouts.md#tip-section).

## Packages

```sh tab="npm"
npm i @ket/js
```

```sh tab="pnpm"
pnpm add @ket/js
```

Then the [compose file](../../deploy/compose.yml), the [plan](../plan/notes.md) and [this section](#packages).

![Logo](../img/logo.svg)

<p align="center"><img src="../img/logo.svg" alt="Logo" width="40"></p>

Set it per <env> and call it.

```tryit op=flags.list
{"env_id": "env_1"}
```

```ts {2}
const a = 1;
const b = "two";
```

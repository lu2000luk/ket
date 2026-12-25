# @ket/piece-ket

[Activepieces](https://www.activepieces.com) piece for [Ket](https://github.com/lu2000luk/ket), self-hosted product
analytics, feature flags and scripts: 21 actions, and the trigger **Hook Fired**, which adds an external script in Ket
when the flow is published, deletes it when the flow is turned off, and checks the signature of every request.

Install it on your own Activepieces (0.82 or later) under **Settings → My Pieces → Install Piece** as `@ket/piece-ket`.
[Setup](https://github.com/lu2000luk/ket/blob/master/docs/admin/integrations/activepieces.md#the-ket-piece)

## Develop

```sh
npm ci
npm run build && npm run typecheck && npm test
```

`npm run build` writes the npm package to `dist/`; publish from there. `actions.gen.ts` and `external-script.gen.ts`
are written by `node scripts/automation-nodes/generate.mjs` at the root of the repository.

MIT

# @ket/n8n-nodes-ket

n8n nodes for [Ket](https://github.com/lu2000luk/ket), self-hosted product analytics, feature flags and scripts.

- **Ket** captures events, reads and changes users, the User Store, flags and incidents, deploys scripts, runs jobs and
  insights. AI agents in n8n can use it as a tool.
- **Ket Trigger** starts a workflow when a hook of Ket fires: an event, a schedule, a new crash, a flag change. It adds
  the external script in Ket when you publish the workflow, deletes it when you unpublish it, and checks the signature
  of every request.

Install it in n8n under **Settings → Community nodes** as `@ket/n8n-nodes-ket`.
[Setup](https://github.com/lu2000luk/ket/blob/master/docs/admin/integrations/n8n.md#the-ket-nodes)

## Develop

```sh
npm ci
npm run build && npm run lint && npm test && npm run scan
```

`properties.gen.ts` and `external-script.gen.ts` are written by `node scripts/automation-nodes/generate.mjs` at the
root of the repository.

MIT

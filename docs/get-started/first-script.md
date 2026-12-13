# Run your first script

A script is a TypeScript or JavaScript file that registers **hooks**: functions Ket calls when something
happens, such as an event arriving, an AI request, a crash or a schedule. Scripts run inside Ket in sandboxed
workerd, next to your data, with no direct network access. They are versioned per project and deployed per
environment.

This page writes a hook that marks a user as welcomed when they sign up, deploys it to `dev` and triggers it with
the event from [Send your first event](first-event.md).

## 1. The script

```ts
capabilities({ kv: "write" });

events.event("signup").trigger = async (ctx) => {
  if (!ctx.user) return;
  await ctx.user.kv.set("welcomed", true);
  ctx.log.info("welcomed", { user: ctx.user.id });
};
```

- `capabilities` declares up front what the script may touch; here, writing to the per-user key-value store.
  A call outside the declared capabilities fails.
- `events.event("signup").trigger` is the hook: it runs for every `signup` event. Assigning to it registers the
  sync form, which runs in order per user; `events.event("signup").trigger.background` would run without
  holding anything up.
- `ctx` carries the event, the user and helpers such as `ctx.log` and `ctx.user.kv`.

## 2. Deploy it from the dashboard

Open **Scripts → New script**, name it `welcome`, paste the code and **Save**. Then **Deploy** it to `dev`.

## 3. Trigger it

Send the `signup` event again:

```sh
curl -X POST http://localhost:8080/i/v1/e \
  -H "Authorization: Bearer ket_pk_…" \
  -H "Content-Type: application/json" \
  -d '{"event": "signup", "app_user_id": "u_42"}'
```

The script's **Invocations** tab shows the run and its `welcomed` log line. Your backend reads the
value with the secret key:

```sh
curl "http://localhost:8080/c/v1/users/u_42/kv?keys=welcomed" -H "Authorization: Bearer ket_sk_…"
```

## 4. The same from your terminal

The `ket` CLI keeps scripts in a folder of your own repository, runs them locally in the same runtime and tests
them before they deploy.

`ket init` needs the project and environment ids: `GET /api/v1/me` with your token lists them.

```sh
npx @ket/cli init --url http://localhost:8080 --project prj_… --env dev=env_…,prod=env_…
cd ket && npm i                                   # ket/: ket.config.ts, scripts/welcome.ts and its test
npx ket login                                     # signs in through the browser
npx ket types                                     # types generated from your environment
npx ket scripts test                              # runs scripts/*.test.ts locally
npx ket scripts push                              # uploads a new version
npx ket scripts deploy welcome --env dev
```

`ket dev` runs the scripts locally while you edit, with a local stand-in for Ket's data. Each project is also a
git repository (`http://localhost:8080/<org>/<project>.git`) whose pushes can deploy on their own.

## Next

- [Scripts](../scripts/README.md): hooks, effects, durable jobs, cron, testing and deploying.
- [Hook reference](../reference/hooks.md): every hook, its deadline and what it may return.
- [Script API](../reference/scripts/README.md): every global and helper.

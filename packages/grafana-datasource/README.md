# Ket data source for Grafana

Saved insights, KetQL queries and chart annotations of a self-hosted Ket in Grafana. Queries run on the Grafana
server, so Grafana alert rules and query caching work on them. Needs Grafana 11.6 or later.

Setup, queries, variables and alerting are described in Ket's docs: Admin, Integrations, Grafana
(`docs/admin/integrations/grafana.md` in the Ket repository).

## Build

Node and pnpm come from the repository's `mise.toml`, Go (1.27.4, for this package only) from `mise.toml` here:

```sh
pnpm install --filter @ket/grafana-datasource
cd packages/grafana-datasource && mise trust && mise install go
mise x -- pnpm package                          # out/ket-ket-datasource-<version>.zip, backend for five platforms
mise x -- pnpm build:backend --targets host     # dist/ with the backend of this machine only
```

`dist/` is the plugin folder: Grafana loads it from `<plugins>/ket-ket-datasource`.

## Sign it for your Grafana

An unsigned plugin loads only when Grafana allows its id
(`GF_PLUGINS_ALLOW_LOADING_UNSIGNED_PLUGINS=ket-ket-datasource`). A private signature removes that setting. It is
free and valid only for the Grafana addresses you name.

1. In Grafana Cloud (a free account is enough) create an access policy with the scope `plugins:write` and a token.
2. Grafana signs a plugin only when its id starts with your Grafana Cloud organization's slug, so build it under
   your own id. The data source `type` in provisioning files and dashboards is then that id.
3. Sign after the build and before you copy or zip the folder; `--rootUrls` is the `root_url` of your Grafana:

```sh
mise x -- pnpm build:backend --id acme-ket-datasource
GRAFANA_ACCESS_POLICY_TOKEN=glc_… pnpm run sign --rootUrls https://grafana.example.com/
cp -r dist /var/lib/grafana/plugins/acme-ket-datasource
```

Signing covers every file: sign again after each build ([Grafana's guide](https://grafana.com/developers/plugin-tools/publish-a-plugin/sign-a-plugin)).

## Develop

`pnpm test` and `pnpm typecheck` cover the editors; `mise x -- go test ./...` the backend, against a fake Ket and the
committed OpenAPI spec. Grafana's own packages (`@grafana/data`, `runtime`, `ui`) are provided by Grafana at run
time; `src/grafana.d.ts` types the part in use, so the workspace does not install them.

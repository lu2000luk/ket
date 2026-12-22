# Admin

Access:

- [How access works](access.md): organizations, projects and environments, roles, permissions, grants and the
  check every call runs
- [Managing members](members.md): adding people, org and project roles, owners, removal, lost passwords
- [API keys and tokens](keys.md): every key kind, grants, IP allowlists, surfaces, rotation, usage and revoking
- [Single sign-on and two-factor sign-in](sso-and-2fa.md): TOTP, recovery codes, OIDC connections, verified
  domains, enforcement
- [Environments and approvals](environments.md): projects, environment kinds and behaviour, approval gates for
  deploys and flag changes
- [Audit log](audit-log.md): what is recorded, search, export, tamper checks, streaming to a SIEM or bucket

Instance:

- [Instance settings](instance-settings.md): settings stored in the instance, restarts, the vault, plugins,
  maintenance mode
- [Docs settings](docs-settings.md): where the agent reads the docs, docs MCP servers, refreshing the local docs
- [Alerts](alerts.md): ops alert rules, incidents, routes, quiet hours, `utils.notify`

Connections:

- [Integrations](integrations/README.md): chat apps, incident tools, Grafana, Prometheus, Loki and Tempo, crash
  imports, workflow tools (n8n, Node-RED, Activepieces, Windmill)
- [Connecting app databases](connectors.md): Postgres, MySQL, Redis and more for scripts
- [The Ket agent](agent.md): the built-in agent, its tools and approvals
- [Connecting MCP clients](mcp.md): Claude and other MCP clients, tokens, toolsets

Privacy and compliance:

- [Consent and cookies](consent.md): consent modes, regions, the banner, Google Consent Mode
- [Data request forms](../guides/data-request-form.md): privacy requests from the people who use your app
- [Compliance](compliance/README.md): records, contracts and audits for an install

When something goes wrong: [Troubleshooting](troubleshooting.md).

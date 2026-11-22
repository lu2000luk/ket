defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5); spend and logging (#79): `Ket.AI.Window` (R-12 windows),
  `Ket.AI.Spend` (live counters, §10.1), `Ket.AI.Cost`, `Ket.AI.Settings` (env AI settings), `Ket.AI.LogLevel`
  (§12.1), `Ket.AI.Capture` (response capture buffer), `Ket.AI.Redact` (§12.3) and `Ket.AI.Observe` (request rows,
  bodies, DSR and lifecycle; `Ket.AI.Observe.Writer`, `Ket.AI.Observe.Read`); realtime (#169, §25.7):
  `Ket.AI.Realtime` (session usage, audio seconds, log copies) and `Ket.AI.Realtime.Upstream` (the provider
  WebSocket). The `/ai/` routes are `KetWeb.AI` (realtime sessions: `KetWeb.AI.Realtime`).
  Ops: `ai_providers.*`, `ai_direct_models.*`, `ai_settings.*`, `ai_spend.*` and `ai_requests.*` (`Ket.Ops.AI.*`).
  """
  use Boundary,
    deps: [
      Ket.CH,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Adapter,
      Attempt,
      Capture,
      Conns,
      Cost,
      DirectModel,
      Formats,
      Jobs.PruneBodies,
      LogLevel,
      Observe,
      Observe.Read,
      Observe.Writer,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Realtime,
      Realtime.Upstream,
      Redact,
      Redacted,
      Relay,
      Settings,
      Snapshot,
      Spend,
      SSE.Scan,
      Usage,
      Window
    ]

  @doc "This context's `Ket.Jobs` contribution: the daily prune of stored AI body objects."
  def jobs, do: [crontab: [Ket.AI.Jobs.PruneBodies.cron()]]
end

defmodule Ket.AI do
  @moduledoc """
  The AI proxy / gateway (04). This step holds the provider registry (R-8, 04 §4.1, §11): `Ket.AI.Providers`
  (org- and project-level providers, project overrides and disables, apiKey storage as secrets, `<slug>/<model>`
  resolution and the direct access toggle of OD-57), `Ket.AI.Provider` (the compiled form adapters take),
  `Ket.AI.Presets` (`priv/ai/presets.json`) and `Ket.AI.Probe` (the test call); the hot path (#73): `Ket.AI.Snapshot`
  (env AI snapshot, §4.3), `Ket.AI.Adapter` and its four apiType adapters (§4.2), `Ket.AI.Relay` and `Ket.AI.Conns`
  (upstream HTTP/1.1 on Mint, §3.3), `Ket.AI.Formats` (ingress parse and error envelopes), `Ket.AI.SSE.Scan` and
  `Ket.AI.Usage` (passthrough usage, §3.4, §5.5); `Ket.AI.Adapter.Custom` (the `custom` apiType's conversion
  scripts, §4.4, #139); translation (#74): `Ket.AI.IR`, `Ket.AI.Translate` (codecs per format, `Translate.Stream` for
  SSE) and `Ket.AI.ParamMatrix` (`priv/ai/param_matrix.json`, §5.3). The `/ai/` routes are `KetWeb.AI`. Ops:
  `ai_providers.*` (with `ai_providers.simulate_convert`, the custom dry run, and `ai_providers.templates`, the shipped
  Vertex AI and Bedrock SigV4 scripts of `Ket.AI.Templates`, #84) and
  `ai_direct_models.*` (`Ket.Ops.AI.*`).
  """
  use Boundary,
    deps: [
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Repo,
      Ket.Scripts,
      Ket.Secrets,
      Ket.Tenancy,
      Ket.Types.JSON,
      Ket.Vault
    ],
    exports: [
      Adapter,
      Adapter.Custom,
      Attempt,
      Conns,
      DirectModel,
      Formats,
      IR,
      ParamMatrix,
      Presets,
      Probe,
      Provider,
      ProviderDisable,
      ProviderRow,
      Providers,
      Redacted,
      Relay,
      Snapshot,
      SSE.Scan,
      Templates,
      Translate,
      Translate.Stream,
      Usage
    ]
end

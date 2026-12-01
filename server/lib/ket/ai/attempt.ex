defmodule Ket.AI.Attempt do
  @moduledoc """
  One upstream attempt (04 §3.2 step 7, §7.7): what an adapter's `build/3` needs besides the provider. `format` is
  the egress format (the ingress one on passthrough), `body` the decoded client body (nil for Gemini, whose bytes
  are forwarded unchanged), `client_headers` the lowercased request headers (adapters forward the few they own,
  e.g. `anthropic-version`), `n` the attempt number (1-based), `prompt_cache_key` the auto OpenAI cache key of 04 §8.3
  (set by OA-format adapters when the client sent none), `api_version` the client's API version where the path
  carries one (Gemini Live `v1alpha`), `catalog` the target's catalog row data when the caller looked it up (with the
  project's overrides), `strict_params` the client asked `ket-translation: strict-params` (no param is dropped),
  `correction` what the param self-heal changed and its warning (`Ket.AI.ParamCorrections`), saved once the healed
  attempt succeeds.
  """
  @enforce_keys [:format, :upstream_model]
  defstruct [
    :format,
    :upstream_model,
    :body,
    :conversation_id,
    :prompt_cache_key,
    :api_version,
    :catalog,
    :correction,
    strict_params: false,
    op: :chat,
    stream: false,
    client_headers: [],
    forward_provider_prefs: false,
    n: 1
  ]

  @type t :: %__MODULE__{
          format: atom(),
          upstream_model: String.t(),
          body: map() | nil,
          conversation_id: String.t() | nil,
          prompt_cache_key: String.t() | nil,
          api_version: String.t() | nil,
          catalog: map() | nil,
          correction: {map(), String.t()} | nil,
          strict_params: boolean(),
          op: :chat | :count_tokens | :edit | :variation | :translate,
          stream: boolean(),
          client_headers: [{String.t(), String.t()}],
          forward_provider_prefs: boolean(),
          n: pos_integer()
        }
end

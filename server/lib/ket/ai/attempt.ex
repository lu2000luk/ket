defmodule Ket.AI.Attempt do
  @moduledoc """
  One upstream attempt (04 §3.2 step 7, §7.7): what an adapter's `build/3` needs besides the provider. `format` is
  the egress format (the ingress one on passthrough), `body` the decoded client body (nil for Gemini, whose bytes
  are forwarded unchanged), `client_headers` the lowercased request headers (adapters forward the few they own,
  e.g. `anthropic-version`), `n` the attempt number (1-based).
  """
  @enforce_keys [:format, :upstream_model]
  defstruct [
    :format,
    :upstream_model,
    :body,
    :conversation_id,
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
          op: :chat | :count_tokens | :edit | :variation | :translate,
          stream: boolean(),
          client_headers: [{String.t(), String.t()}],
          forward_provider_prefs: boolean(),
          n: pos_integer()
        }
end

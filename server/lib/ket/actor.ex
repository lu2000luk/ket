defmodule Ket.Actor do
  @moduledoc """
  Who is acting (01 §4.5). `scopes` and `env_ids` are `:all` or a list. `key_kind` is the `api_keys.kind`
  an api-key actor came from (`:pk` and `:sk` are both `kind: :api_key`); nil for other actors. `key_id` is the `api_keys.id` of the key that authenticated (also for PATs, whose `id` is the member).
  `grants` is `:all` (no key-level restriction) or the R-19 grants compiled by `Ket.Keys.Grants.compile/2`; `via`
  the surface the key authenticated on (`:rest | :mcp | :git | :sdk | :obs`, nil when not over a key; `:scratchpad` for the
  calls of a scratch run, 03 §22). A `:peer` actor (21 §8.2) is another Ket instance using a `ket_shr_` key: `id` is
  the `ksh_` share, `on_behalf_of` the peer's instance id, `share` the share's scope (`Ket.Ops.PeerGate` checks it).
  """
  use Boundary, deps: [], exports: []

  @doc "A model: an agent or MCP token, or a `pat`/`sat` used on `/mcp` (07 §4.10: the same gate as `:mcp` actors)."
  defguard is_model(actor)
           when :erlang.map_get(:kind, actor) in [:agent, :mcp] or
                  :erlang.map_get(:via, actor) == :mcp

  @doc "`is_model/1` as a function."
  def model?(actor) when is_model(actor), do: true
  def model?(_actor), do: false

  defstruct [
    :kind,
    :id,
    :org_id,
    :on_behalf_of,
    :request_id,
    :key_kind,
    :key_id,
    :via,
    :share,
    scopes: :all,
    env_ids: :all,
    grants: :all
  ]

  @type t :: %__MODULE__{
          kind:
            :member
            | :service_account
            | :api_key
            | :agent
            | :mcp
            | :script
            | :system
            | :share
            | :krm
            | :peer,
          id: String.t(),
          org_id: String.t() | nil,
          on_behalf_of: String.t() | nil,
          scopes: [String.t()] | :all,
          env_ids: [String.t()] | :all,
          request_id: String.t() | nil,
          key_kind: atom() | nil,
          key_id: String.t() | nil,
          via: :rest | :mcp | :git | :sdk | :obs | :cli | :scratchpad | nil,
          grants: :all | map(),
          share: map() | nil
        }
end

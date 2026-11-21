defmodule Ket.Actor do
  @moduledoc """
  Who is acting (01 §4.5). `scopes` and `env_ids` are `:all` or a list. `key_kind` is the `api_keys.kind`
  an api-key actor came from (`:pk` and `:sk` are both `kind: :api_key`); nil for other actors. `key_id` is the `api_keys.id` of the key that authenticated (also for PATs, whose `id` is the member).
  """
  use Boundary, deps: [], exports: []

  defstruct [
    :kind,
    :id,
    :org_id,
    :on_behalf_of,
    :request_id,
    :key_kind,
    :key_id,
    scopes: :all,
    env_ids: :all
  ]

  @type t :: %__MODULE__{
          kind: :member | :service_account | :api_key | :agent | :mcp | :script | :system,
          id: String.t(),
          org_id: String.t() | nil,
          on_behalf_of: String.t() | nil,
          scopes: [String.t()] | :all,
          env_ids: [String.t()] | :all,
          request_id: String.t() | nil,
          key_kind: atom() | nil,
          key_id: String.t() | nil
        }
end

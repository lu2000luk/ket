defmodule Ket.AI.RoutingRule do
  @moduledoc """
  An env routing rule (`ai_routing_rules`, `rtr_`, 04 §7.2): `when_expr` is KEX over the routing variables, `action`
  one of `{"route": alias}` (optionally with `params`), `{"params": {...}}` or `{"deny": code, "message"?}`. Rules run
  in `position` order; the first enabled match wins.
  """
  use Ket.ID.Schema, prefix: "rtr"

  @type t :: %__MODULE__{}

  schema "ai_routing_rules" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :position, :integer
    field :name, :string
    field :when_expr, :string
    field :action, Ket.Types.JSON, default: %{}
    field :enabled, :boolean, default: true
    timestamps()
  end
end

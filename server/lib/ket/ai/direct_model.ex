defmodule Ket.AI.DirectModel do
  @moduledoc """
  The per-model direct access choice (`ai_direct_models`, OD-57, 04 §2.2): a row is an explicit choice for
  `<slug>/<upstream_model>` in that environment, `enabled` on or off. A catalog model without a row follows the
  project/env default "new catalog models allow direct access" (`Ket.AI.Providers.direct_default/2`, off unless
  set). `on_client_abort` is `cancel`, `drain` or `%{when: KEX}` (`Ket.AI.AbortPolicy`, 04 §3.6).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ai_direct_models" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :provider_id, Ket.ID.Type, prefix: "prv", primary_key: true
    field :upstream_model, :string, primary_key: true
    field :enabled, :boolean, default: true
    field :on_client_abort, Ket.AI.AbortPolicy, default: :cancel
    field :updated_at, :utc_datetime_usec
  end
end

defmodule Ket.Query.Compiled do
  @moduledoc """
  One compiled statement: `sql`, bound `params` (a map for `Ket.Analytics.query/2`), backend `settings`, and what the
  shaper needs (`kind`, `period`, per-series `plans`, `interval`, `timezone`).
  """
  defstruct [:kind, :sql, :params, :settings, :period, :interval, :timezone, plans: []]

  @type t :: %__MODULE__{
          kind: atom,
          sql: String.t(),
          params: %{String.t() => term},
          settings: keyword,
          period: :current | :previous,
          interval: String.t(),
          timezone: String.t(),
          plans: [:rollup | :raw]
        }
end

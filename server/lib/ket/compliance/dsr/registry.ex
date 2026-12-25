defmodule Ket.Compliance.DSR.Registry do
  @moduledoc """
  Every `Ket.Compliance.DSR.Store` (06 §5.6.2). A request gets one task per store; the coverage test
  (`test/ket/compliance/dsr_coverage_test.exs`) fails when a ClickHouse table with a `subject_columns` header or a
  schema whose `__data_classes__/0` lists an `:identifier` is covered by no store here (and is not exempt).

  Stores of contexts that themselves depend on `Ket.Compliance` (feedback, AI, revenue, growth) are listed by module name
  and called only through the behaviour, the plugin direction Boundary cannot express without a cycle (as
  `Ket.Policies` calls its hook runner).
  """
  alias Ket.Compliance.DSR.Stores

  @stores [
    Stores.Events,
    Stores.Users,
    Stores.Sessions,
    Stores.Crashes,
    Stores.Feedback,
    Stores.ConsentRecords,
    Stores.AI,
    Stores.Scripts,
    Stores.Flags,
    Stores.Deliveries,
    Stores.AudienceLists,
    Stores.BroadcastRecipients,
    Stores.Policies,
    Stores.Revenue,
    Stores.Cohorts,
    Stores.Objects,
    Stores.UserKV,
    Stores.Computed,
    Stores.Otel,
    Ket.Feedback.DSRStore,
    Ket.AI.DSRStore,
    Ket.Revenue.DSRStore,
    Ket.Growth.DSRStore,
    Ket.Messaging.Sync.DSRStore,
    Ket.DataRequests.DSRStore
  ]

  @doc "The registered store modules (`config :ket, Ket.Compliance.DSR, stores:` replaces them in tests)."
  @spec stores() :: [module()]
  def stores, do: Application.get_env(:ket, Ket.Compliance.DSR, [])[:stores] || @stores

  @doc "Every registered store module, ignoring test overrides."
  @spec all() :: [module()]
  def all, do: @stores

  @doc "The store named `name`."
  @spec fetch(String.t()) :: {:ok, module()} | :error
  def fetch(name) do
    case Enum.find(stores(), &(&1.name() == name)) do
      nil -> :error
      m -> {:ok, m}
    end
  end
end

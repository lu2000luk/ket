defmodule Ket.Messaging.Log do
  @moduledoc """
  The analytics side of the delivery log (05 §2.4 `deliveries`): one row per status change, batched per node and
  written with one `Ket.Analytics.insert_encoded/3` every `flush_ms` (1 s) or `max_batch` rows, never on the send
  or callback path. A failed insert keeps its rows for the next flush, up to `max_rows` (50k; newer rows are dropped
  beyond). Every row is also the telemetry event `[:ket, :messaging, :delivery]` (metadata `row`).

  One per node (`Ket.Application`); `config :ket, Ket.Messaging.Log, enabled: false` leaves it out (tests).
  """
  use GenServer
  require Logger

  alias Ket.Compliance.Retention
  alias Ket.Messaging.Delivery

  @columns ~w(env_id ts delivery_id user_id channel provider connection_id template_id template_version journey_id
              journey_version node_id topic category source status reason provider_message_id cost_micros
              retention_days run_id variant link_index machine_open)
  @types [
    "UUID",
    "DateTime64(3, 'UTC')",
    "UUID",
    "UUID",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "UUID",
    "UUID",
    "UInt32",
    "UUID",
    "UInt32",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "LowCardinality(String)",
    "String",
    "Int64",
    "UInt16",
    "UUID",
    "LowCardinality(String)",
    "UInt16",
    "Bool"
  ]
  @zero <<0::128>>
  @row_fields ~w(env_id user_id channel provider connection_id template_id template_version journey_id
                 journey_version node_id topic category source status reason provider_message_id cost_micros
                 run_id variant)a
  # String/UInt columns: a missing value is written as the column's zero
  @row_defaults %{
    provider: "",
    template_version: 0,
    journey_version: 0,
    node_id: "",
    topic: "",
    reason: "",
    provider_message_id: "",
    cost_micros: 0,
    variant: "",
    link_index: 0,
    machine_open: false
  }
  @defaults [flush_ms: 1_000, max_batch: 10_000, max_rows: 50_000]

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The child specs of a node: the batcher unless disabled."
  def child_specs do
    if Keyword.get(Application.get_env(:ket, __MODULE__, []), :enabled, true),
      do: [{__MODULE__, []}],
      else: []
  end

  @doc "Logs the current status of `d` at `at`; `extra`: `link_index`, `machine_open` (see the moduledoc)."
  @spec record(Delivery.t(), DateTime.t(), map()) :: :ok
  def record(%Delivery{} = d, at, extra \\ %{}) do
    row =
      d
      |> Map.take(@row_fields)
      |> Map.merge(Map.take(extra, [:link_index, :machine_open]))
      |> Map.merge(%{ts: at, delivery_id: d.id})
      |> Map.merge(@row_defaults, fn _k, v, default -> if(v == nil, do: default, else: v) end)

    :telemetry.execute([:ket, :messaging, :delivery], %{count: 1}, %{row: row})

    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:row, row})
    end
  end

  @doc "Writes the buffered rows now."
  def flush, do: GenServer.call(__MODULE__, :flush, 30_000)

  @impl true
  def init(opts) do
    cfg = Keyword.merge(@defaults, Keyword.merge(Application.get_env(:ket, __MODULE__, []), opts))
    Process.send_after(self(), :tick, cfg[:flush_ms])
    {:ok, %{cfg: cfg, rows: [], n: 0}}
  end

  @impl true
  def handle_cast({:row, row}, s) do
    cond do
      s.n >= s.cfg[:max_rows] -> {:noreply, s}
      s.n + 1 >= s.cfg[:max_batch] -> {:noreply, write(%{s | rows: [row | s.rows], n: s.n + 1})}
      true -> {:noreply, %{s | rows: [row | s.rows], n: s.n + 1}}
    end
  end

  @impl true
  def handle_call(:flush, _from, s), do: {:reply, :ok, write(s)}

  @impl true
  def handle_info(:tick, s) do
    Process.send_after(self(), :tick, s.cfg[:flush_ms])
    {:noreply, write(s)}
  end

  defp write(%{rows: []} = s), do: s

  defp write(s) do
    rows = Enum.reverse(s.rows)
    days = retention(rows)
    data = rows |> Enum.map(&encode(&1, days)) |> Ket.Analytics.encode(@types)

    case Ket.Analytics.insert_encoded("deliveries", data, columns: @columns, conn: :write) do
      :ok ->
        %{s | rows: [], n: 0}

      {:error, e} ->
        Logger.warning("messaging log: #{length(rows)} delivery rows not written: #{inspect(e)}")
        s
    end
  rescue
    e ->
      Logger.warning("messaging log: delivery rows not written: #{Exception.message(e)}")
      s
  end

  defp retention(rows) do
    for env_id <- rows |> Enum.map(& &1.env_id) |> Enum.uniq(), into: %{} do
      env = Ket.Tenancy.get_environment(env_id)
      {env_id, (env && Retention.days(env, "deliveries")) || 180}
    end
  end

  defp encode(r, days) do
    [
      uuid(r.env_id),
      r.ts,
      uuid(r.delivery_id),
      uuid(r.user_id),
      r.channel,
      r.provider,
      uuid(r.connection_id),
      uuid(r.template_id),
      r.template_version,
      uuid(r.journey_id),
      r.journey_version,
      r.node_id,
      r.topic,
      r.category,
      r.source,
      r.status,
      r.reason,
      r.provider_message_id,
      r.cost_micros,
      Map.fetch!(days, r.env_id),
      uuid(r.run_id),
      r.variant,
      r.link_index,
      r.machine_open == true
    ]
  end

  defp uuid(nil), do: @zero

  defp uuid(id) do
    case Ket.ID.decode(id) do
      {:ok, {_, bin}} -> bin
      :error -> @zero
    end
  end
end

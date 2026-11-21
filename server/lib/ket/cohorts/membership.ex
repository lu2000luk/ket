defmodule Ket.Cohorts.Membership do
  @moduledoc """
  The per-node cache behind `Ket.Cohorts.member_of/3` (02 §17.2; flags targeting through
  `profile_for_eval.cohorts`, scripts).

  Consistency (02 §10.6): membership is what the latest materialization of each cohort wrote, so a user enters or
  leaves a dynamic cohort up to one refresh (15 minutes) plus the run after the change that qualifies them, the same
  view insight filters have. A finished materialization broadcasts `{:cohort_members, env_id}` on `Ket.PubSub` topic
  `"cohorts:members"`; every node then moves the env to a new generation, which retires its cached answers. An
  answer is also dropped after #{div(60_000, 1000)} s in case a broadcast was lost (netsplit).

  ETS `:ket_cohort_membership` (env and user as UUIDs): `{{env_id, user_id}, generation, cohort_ids, cached_at_ms}` and
  `{{:gen, env_id}, generation}`. Bounded: past #{200_000} rows the user rows are dropped.
  """
  use GenServer

  alias Ket.Query.Ctx

  @table :ket_cohort_membership
  @topic "cohorts:members"
  @ttl_ms 60_000
  @max_rows 200_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc false
  def topic, do: @topic

  @doc "Tells every node that `env_id`'s (`env_` id or UUID) cohort members changed."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    case Ctx.new(env_id: env_id) do
      {:ok, %{env_id: uuid}} ->
        Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:cohort_members, uuid})

      _ ->
        :ok
    end
  end

  @doc "The cached cohort ids of the user, or `:miss`."
  @spec get(String.t(), String.t()) :: {:ok, [String.t()]} | :miss
  def get(env_id, user_id) do
    now = System.monotonic_time(:millisecond)
    gen = gen(env_id)

    case lookup({env_id, user_id}) do
      [{_, ^gen, ids, at}] when now - at < @ttl_ms -> {:ok, ids}
      _ -> :miss
    end
  end

  @doc "Caches an answer read at generation `gen` (taken before the read, so a change during it is not hidden)."
  @spec put(String.t(), String.t(), non_neg_integer, [String.t()]) :: :ok
  def put(env_id, user_id, gen, ids) do
    if started?() do
      if :ets.info(@table, :size) > @max_rows,
        do: :ets.select_delete(@table, [{{{:_, :_}, :_, :_, :_}, [], [true]}])

      :ets.insert(@table, {{env_id, user_id}, gen, ids, System.monotonic_time(:millisecond)})
    end

    :ok
  end

  @doc "The env's current generation on this node."
  @spec gen(String.t()) :: non_neg_integer
  def gen(env_id) do
    case lookup({:gen, env_id}) do
      [{_, g}] -> g
      [] -> 0
    end
  end

  defp started?, do: :ets.whereis(@table) != :undefined

  defp lookup(key), do: if(started?(), do: :ets.lookup(@table, key), else: [])

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true, write_concurrency: true])
    :ok = Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, nil}
  end

  @impl true
  def handle_info({:cohort_members, env_id}, state) do
    :ets.update_counter(@table, {:gen, env_id}, 1, {{:gen, env_id}, 0})
    {:noreply, state}
  end
end

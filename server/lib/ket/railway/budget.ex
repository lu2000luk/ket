defmodule Ket.Railway.Budget do
  @moduledoc """
  The Railway API budget per token (27 §7.3), node-local in one ETS table this process owns.

  - **Hourly budget** from the response headers (`X-RateLimit-Limit`, `-Remaining`, `-Reset`, `observe/3`):
    background calls (the poller's streams, health) may use at most `share` of the hourly limit (default 50 %), so
    the rest stays for on-demand calls (the connect flow, request detail, scaling). `acquire/3` refuses a
    background call once the remaining requests fall to the reserved part.
  - **Stretching** (`plan/3`): when the projected hourly use of the streams exceeds the share, the lowest priority
    stream doubles its interval first (×2 per step, at most 16×), then the next one up.
  - **429 pause**: a 429 pauses every call of the token until `Retry-After` (`pause/3`).
  - **Per-second bucket**: a token bucket of the plan's per-second limit (Free 5, Hobby 10, Pro 50, derived from the
    hourly limit; 10 while it is unknown) that `acquire/3` takes from.

  Keys are `key/1` of the token (a hash prefix), never the token. shortcut: the hourly budget is per node, so N nodes
  polling with one token see N times the use until the headers report it; the poller runs on one jobs node.
  """
  use GenServer

  @table __MODULE__
  @max_stretch 16
  @default_share 0.5

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, nil}
  end

  @doc "The budget key of a token."
  @spec key(String.t()) :: String.t()
  def key(token),
    do: :crypto.hash(:sha256, token) |> binary_part(0, 12) |> Base.encode16(case: :lower)

  @doc """
  May a call of `class` (`:background` | `:on_demand`) go now? `:ok` (a bucket token taken), `{:wait, ms}` (the
  per-second bucket is empty), `{:error, {:paused, retry_after_s}}` after a 429, `{:error, :budget}` for a background
  call over its share. `opts`: `now` (ms), `share`.
  """
  @spec acquire(String.t(), :background | :on_demand, keyword()) ::
          :ok | {:wait, pos_integer()} | {:error, {:paused, pos_integer()} | :budget}
  def acquire(key, class, opts \\ []) do
    # the read-modify-write of the bucket is serialized per key (node-local lock) so concurrent callers cannot
    # all take the same last token
    :global.trans({{__MODULE__, key}, self()}, fn -> do_acquire(key, class, opts) end, [node()])
  end

  defp do_acquire(key, class, opts) do
    now = Keyword.get_lazy(opts, :now, &now/0)
    s = state(key)

    cond do
      s.paused_until > now ->
        {:error, {:paused, div(s.paused_until - now + 999, 1000)}}

      class == :background and over_share?(s, Keyword.get(opts, :share, @default_share), now) ->
        {:error, :budget}

      true ->
        take(key, s, now)
    end
  end

  defp over_share?(%{limit: limit, remaining: rem, reset_at: reset}, share, now)
       when is_integer(limit) and is_integer(rem) do
    # past the reset the window is fresh again
    (reset == nil or reset > now) and rem <= limit * (1 - share)
  end

  defp over_share?(_s, _share, _now), do: false

  defp take(key, s, now) do
    rps = rps(s.limit)
    tokens = min(rps * 1.0, s.tokens + (now - s.bucket_at) * rps / 1000)

    if tokens >= 1 do
      put(key, %{s | tokens: tokens - 1, bucket_at: now})
      :ok
    else
      {:wait, max(1, ceil((1 - tokens) * 1000 / rps))}
    end
  end

  @doc "The plan's per-second limit for an hourly `limit` (27 §3.2): Free 5, Hobby 10, Pro 50."
  @spec rps(non_neg_integer() | nil) :: pos_integer()
  def rps(nil), do: 10
  def rps(limit) when limit <= 100, do: 5
  def rps(limit) when limit <= 1_000, do: 10
  def rps(_limit), do: 50

  @doc """
  Records a response's rate-limit headers (lower-case names); a 429 also pauses the token until `Retry-After`
  (seconds; 60 s when absent or a date). `opts`: `now` (ms).
  """
  @spec observe(String.t(), [{String.t(), String.t()}], keyword()) :: :ok
  def observe(key, headers, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &now/0)
    s = state(key)
    h = Map.new(headers)

    s = %{
      s
      | limit: int(h["x-ratelimit-limit"]) || s.limit,
        remaining: int(h["x-ratelimit-remaining"]) || s.remaining,
        reset_at: reset_at(h["x-ratelimit-reset"], now) || s.reset_at,
        observed_at: now
    }

    put(key, s)

    if Keyword.get(opts, :status) == 429,
      do: pause(key, retry_after(h["retry-after"]), now: now)

    :ok
  end

  @doc "Pauses every call of the token for `seconds`."
  @spec pause(String.t(), pos_integer(), keyword()) :: :ok
  def pause(key, seconds, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &now/0)
    s = state(key)
    put(key, %{s | paused_until: max(s.paused_until, now + seconds * 1000)})
    :ok
  end

  @doc """
  Stretches `streams` (`[%{name, priority, every_s}]`, priority 1 = most important) so their projected hourly calls
  fit `share` of `limit`: the lowest priority stream doubles first, up to #{@max_stretch}×, then the next. Returns
  `{streams with every_s and stretch, throttled?}`; an unknown limit stretches nothing.
  """
  @spec plan([map()], non_neg_integer() | nil, number()) :: {[map()], boolean()}
  def plan(streams, limit, share \\ @default_share)

  def plan(streams, nil, _share), do: {Enum.map(streams, &Map.put(&1, :stretch, 1)), false}

  def plan(streams, limit, share) do
    allowed = limit * share
    start = Enum.map(streams, &Map.put(&1, :stretch, 1))
    planned = stretch(Enum.sort_by(start, & &1.priority, :desc), allowed)
    stretched = Map.new(planned, &{&1.name, &1})
    out = Enum.map(start, &Map.fetch!(stretched, &1.name))
    {out, Enum.any?(out, &(&1.stretch > 1))}
  end

  defp stretch(streams, allowed) do
    if projected(streams) <= allowed do
      streams
    else
      case Enum.split_while(streams, &(&1.stretch >= @max_stretch)) do
        {_all, []} ->
          streams

        {done, [s | rest]} ->
          stretch(done ++ [%{s | stretch: s.stretch * 2} | rest], allowed)
      end
    end
  end

  @doc "Projected calls per hour of `streams` at their stretched intervals."
  @spec projected([map()]) :: float()
  def projected(streams),
    do:
      Enum.reduce(streams, 0.0, fn s, acc ->
        acc + 3600 / (s.every_s * Map.get(s, :stretch, 1))
      end)

  @doc "What is known of a token: `limit`, `remaining`, `reset_at` / `paused_until` / `observed_at` (ms; 0 = none)."
  @spec state(String.t()) :: map()
  def state(key) do
    case :ets.lookup(@table, key) do
      [{^key, s}] ->
        s

      [] ->
        %{
          limit: nil,
          remaining: nil,
          reset_at: nil,
          paused_until: 0,
          observed_at: nil,
          tokens: 10.0,
          bucket_at: 0
        }
    end
  end

  @doc "Whether `key`'s periodic task named `what` is due (`every_s` since its last run on this node), marking it run."
  @spec due?(term(), pos_integer(), keyword()) :: boolean()
  def due?(what, every_s, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &now/0)

    case :ets.lookup(@table, {:due, what}) do
      [{_, at}] when now - at < every_s * 1000 ->
        false

      _ ->
        :ets.insert(@table, {{:due, what}, now})
        true
    end
  end

  @doc false
  # tests
  def reset(key), do: :ets.delete(@table, key)

  defp put(key, s), do: :ets.insert(@table, {key, s})

  defp now, do: System.system_time(:millisecond)

  defp int(nil), do: nil

  defp int(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} when n >= 0 -> n
      _ -> nil
    end
  end

  # epoch seconds, or seconds from now when small
  defp reset_at(v, now) do
    case int(v) do
      nil -> nil
      n when n > 1_000_000_000 -> n * 1000
      n -> now + n * 1000
    end
  end

  defp retry_after(v) do
    case int(v) do
      n when is_integer(n) and n > 0 -> n
      _ -> 60
    end
  end
end

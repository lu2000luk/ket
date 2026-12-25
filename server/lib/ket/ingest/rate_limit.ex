defmodule Ket.Ingest.RateLimit do
  @moduledoc """
  ETS token buckets (02 §6.3): per key (pk 2,000 ev/s sustained, 10,000 burst; sk 20,000/100,000) and per client IP
  for pk (300/1,500; IPv6 per /64). A request costs its event count (at least 1). Buckets hold millitokens and are updated by compare-and-swap
  (`:ets.select_replace/2` on the exact old row), so concurrent requests never double-spend.

  Incoming webhook endpoints (`POST /i/v1/hooks/<whk_id>`, 03 §10.1) have a bucket each: 50 requests/s, 200 burst
  (`check_webhook/1`).

  Flag evaluation (`/f/v1/evaluate`, `/f/v1/rules`, OFREP; 05 §6.2) has its own buckets (`check_flags/2`), so
  evaluation traffic and event ingest never starve each other: per key pk 10,000/s (burst 50,000), sk 20,000/s
  (100,000), and per client IP for pk 200/s (1,000); rates `flags_pk`, `flags_sk`, `flags_ip`.

  Limits are per node: the `limit / edge_count` split without Valkey (01 §7.4) is not applied.
  Override with `config :ket, :ingest, rates: %{pk: {rate, burst}, sk: ..., ip: ..., webhook: ...}`.
  """

  @table :ket_ingest_rate
  @idle_ms 60_000
  @defaults %{
    pk: {2_000, 10_000},
    sk: {20_000, 100_000},
    ip: {300, 1_500},
    crash: {1_000, 5_000},
    feedback: {100, 100},
    webhook: {50, 200},
    flags_pk: {10_000, 50_000},
    flags_sk: {20_000, 100_000},
    flags_ip: {200, 1_000},
    webhook_unknown: {5, 20},
    data_requests: {1, 20},
    legal: {2, 40}
  }

  @doc false
  def table, do: @table

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])

  @doc """
  Takes `cost` events from the key's bucket (and the IP's, for pk). `import?` removes the burst allowance
  (`/i/v1/import`, 02 §5.1). An `auth.rate` `{rate, burst}` (the key's own limit, env setting `key_settings`)
  replaces the kind's default for the key bucket. `{:error, seconds}` is the `Retry-After`.
  """
  @spec check(%{kind: :pk | :sk, key_id: String.t()}, String.t(), pos_integer(), boolean()) ::
          :ok | {:error, pos_integer()}
  def check(%{kind: kind, key_id: key_id} = auth, ip, cost, import? \\ false) do
    {rate, burst} =
      case auth do
        %{rate: {_, _} = own} -> share(own, max(length(Ket.Cluster.members(:edge)), 1))
        _ -> limit(kind)
      end

    burst = if import?, do: rate, else: burst
    # an empty batch still costs a token
    cost = max(cost, 1)

    # the IP bucket first: a client over its IP allowance must not drain the (public) key's bucket for everyone
    with :ok <- if(kind == :pk, do: take_ip(ip, cost), else: :ok) do
      take({:key, key_id}, cost, rate, burst)
    end
  rescue
    # the table owner is restarting: fail open, the key was authenticated and the WAL still bounds the node
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc "Takes one flag evaluation request from the key's flag bucket (and the IP's, for pk). `{:error, seconds}` is the `Retry-After`."
  @spec check_flags(%{kind: :pk | :sk, key_id: String.t()}, String.t()) ::
          :ok | {:error, pos_integer()}
  def check_flags(%{kind: kind, key_id: key_id}, ip) do
    with :ok <- if(kind == :pk, do: take_flags_ip(ip), else: :ok) do
      {rate, burst} = limit(if kind == :pk, do: :flags_pk, else: :flags_sk)
      take({:flags, key_id}, 1, rate, burst)
    end
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  defp take_flags_ip(ip) do
    {rate, burst} = limit(:flags_ip)
    take({:flags_ip, ip_bucket(ip)}, 1, rate, burst)
  end

  @doc """
  Takes `cost` from the env's crash bucket (06 §2.3: 1,000 crashes/s, burst 5,000 per env; `rates: %{crash: ...}`).
  Crash envelopes use only this bucket, not the key and IP event buckets. `{:error, seconds}` is the `Retry-After`.
  """
  @spec check_crash(String.t(), pos_integer()) :: :ok | {:error, pos_integer()}
  def check_crash(env_id, cost \\ 1) do
    {rate, burst} = limit(:crash)
    take({:crash, env_id}, cost, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc """
  Takes one feedback item (06 §3.2): from `who`'s bucket (the item's anonymous or app user id; 10 per minute,
  burst 10, per env and node) when given, then the env's feedback bucket (100/s, burst 100; `rates: %{feedback:
  ...}`). `{:error, seconds}` is the `Retry-After`.
  """
  @spec check_feedback(String.t(), String.t() | nil) :: :ok | {:error, pos_integer()}
  def check_feedback(env_id, who) do
    {rate, burst} = limit(:feedback)
    # 10 per minute: a fractional per-second rate (millitokens per ms)
    user = if who, do: take({:feedback_user, env_id, who}, 1, 10 / 60, 10), else: :ok
    with :ok <- user, do: take({:feedback, env_id}, 1, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc """
  Takes one file export of public share link `share_id` (15 §6.9): 10 per minute, burst 10, per token and node.
  `{:error, seconds}` is the `Retry-After`.
  """
  @spec check_share_export(String.t()) :: :ok | {:error, pos_integer()}
  def check_share_export(share_id) do
    take({:share_export, share_id}, 1, 10 / 60, 10)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc "Takes one request from incoming webhook endpoint `id`'s bucket. `{:error, seconds}` is the `Retry-After`."
  @spec check_webhook(String.t()) :: :ok | {:error, pos_integer()}
  def check_webhook(id) do
    {rate, burst} = limit(:webhook)
    take({:whk, id}, 1, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc """
  Takes `cost` from bucket `key` (any term; callers namespace it, e.g. `{:route, env_id, hook, who}`) at
  `{rate, burst}` per second, split across edge nodes like the others. `{:error, seconds}` is the `Retry-After`.
  """
  @spec check_bucket(term(), pos_integer(), {pos_integer(), pos_integer()}) ::
          :ok | {:error, pos_integer()}
  def check_bucket(key, cost, rate_burst) do
    {rate, burst} = share(rate_burst, max(length(Ket.Cluster.members(:edge)), 1))
    take({:custom, key}, cost, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc "Gives back what `check_bucket/3` took with the same arguments, for work that was refused after it."
  @spec give_back(term(), pos_integer(), {pos_integer(), pos_integer()}) :: :ok
  def give_back(key, cost, rate_burst) do
    {_rate, burst} = share(rate_burst, max(length(Ket.Cluster.members(:edge)), 1))
    full = burst * 1000
    :ets.update_counter(@table, {:custom, key}, {2, min(cost, burst) * 1000, full, full})
    :ok
  rescue
    # swept, or the table owner is restarting: the bucket starts full again
    ArgumentError -> :ok
  end

  @doc """
  Takes one request from bucket `key` at `rate` per second (a fraction is fine, e.g. `10 / 3600` for 10 an hour)
  with `burst`, counted on this node only (the OAuth server's registration and token limits, 07 §4.12).
  `{:error, seconds}` is the `Retry-After`.
  """
  @spec check_local(term(), number(), pos_integer()) :: :ok | {:error, pos_integer()}
  def check_local(key, rate, burst) do
    take({:local, key}, 1, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc """
  The app API's per-actor bucket (08 §3.4: 600 requests/min, burst 100 by default): takes `cost` from `key`'s
  bucket at `{rate, burst}` per second, split across the `api` nodes. `{:ok, remaining, reset_s}` (whole requests
  left, seconds until the bucket is full again: the `ratelimit-*` headers) or `{:error, retry_after_s}`.
  """
  @spec check_api(term(), pos_integer(), {pos_integer(), pos_integer()}) ::
          {:ok, non_neg_integer(), non_neg_integer()} | {:error, pos_integer()}
  def check_api(key, cost, rate_burst) do
    {rate, burst} = share(rate_burst, max(length(Ket.Cluster.members(:api)), 1))

    with :ok <- take({:api, key}, cost, rate, burst) do
      tokens =
        case :ets.lookup(@table, {:api, key}) do
          [{_, tokens, _}] -> tokens
          [] -> burst * 1000
        end

      {:ok, div(max(tokens, 0), 1000), ceil((burst * 1000 - tokens) / rate / 1000)}
    end
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined,
        do: {:ok, rate_burst |> elem(1), 0},
        else: reraise(e, __STACKTRACE__)
  end

  @doc """
  Takes one request from the per-IP bucket of webhook requests that name no live endpoint (03 §10.1: probing for
  endpoint ids), 5/s with a burst of 20 per IP (IPv6 per /64); `rates: %{webhook_unknown: ...}` overrides.
  """
  @spec check_unknown_webhook(String.t()) :: :ok | {:error, pos_integer()}
  def check_unknown_webhook(ip) do
    {rate, burst} = limit(:webhook_unknown)
    take({:whk_ip, ip_bucket(ip)}, 1, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc """
  Takes one call of the public data request form endpoints (14 §19) from the client IP's bucket, 1/s with a burst of
  20 (IPv6 per /64); `rates: %{data_requests: ...}` overrides. `{:error, seconds}` is the `Retry-After`.
  """
  @spec check_data_requests(String.t()) :: :ok | {:error, pos_integer()}
  def check_data_requests(ip), do: check_public(:data_requests, ip)

  @doc """
  Takes one call of the public signing and verification pages (22 §14, §25) from the client IP's bucket, 2/s with a
  burst of 40 (IPv6 per /64); `rates: %{legal: ...}` overrides.
  """
  @spec check_legal(String.t()) :: :ok | {:error, pos_integer()}
  def check_legal(ip), do: check_public(:legal, ip)

  defp check_public(kind, ip) do
    {rate, burst} = limit(kind)
    take({kind, ip_bucket(ip)}, 1, rate, burst)
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  @doc "Whether `check_unknown_webhook/1` would pass for `ip`, without taking from the bucket."
  @spec peek_unknown_webhook(String.t()) :: :ok | {:error, pos_integer()}
  def peek_unknown_webhook(ip) do
    {rate, burst} = limit(:webhook_unknown)

    case :ets.lookup(@table, {:whk_ip, ip_bucket(ip)}) do
      [{_, tokens, last}] ->
        have = min(burst * 1000, tokens + max(now() - last, 0) * rate)
        if have < 1000, do: {:error, max(1, ceil((1000 - have) / rate / 1000))}, else: :ok

      [] ->
        :ok
    end
  rescue
    e in ArgumentError ->
      if :ets.whereis(@table) == :undefined, do: :ok, else: reraise(e, __STACKTRACE__)
  end

  defp take_ip(ip, cost) do
    {rate, burst} = limit(:ip)
    take({:ip, ip_bucket(ip)}, cost, rate, burst)
  end

  # IPv6 per /64 (one subscriber's prefix): rotating addresses inside it neither evades the limit nor grows the table
  @doc false
  def ip_bucket(ip) do
    case :inet.parse_address(to_charlist(ip)) do
      # an IPv4-mapped address (::ffff:a.b.c.d) stays one client
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, _, _}} -> ip
      {:ok, {a, b, c, d, _, _, _, _}} -> {a, b, c, d}
      _ -> ip
    end
  end

  @doc false
  def sweep do
    cutoff = now() - @idle_ms
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
  end

  defp limit(kind) do
    rates = Application.get_env(:ket, :ingest, [])[:rates] || %{}
    share(Map.get(rates, kind, @defaults[kind]), max(length(Ket.Cluster.members(:edge)), 1))
  end

  @doc false
  def share({rate, burst}, nodes), do: {max(div(rate, nodes), 1), max(div(burst, nodes), 1)}

  # a batch larger than the burst could never pass: it takes the whole bucket instead
  defp take(key, cost, rate, burst), do: take_milli(key, min(cost, burst) * 1000, rate, burst)

  defp take_milli(key, cost, rate, burst) do
    now = now()

    case :ets.lookup(@table, key) do
      [] ->
        if :ets.insert_new(@table, {key, burst * 1000 - cost, now}),
          do: :ok,
          else: take_milli(key, cost, rate, burst)

      [{_, tokens, last}] ->
        # `rate` events/s = `rate` millitokens/ms
        have = min(burst * 1000, tokens + max(now - last, 0) * rate)

        cond do
          have < cost -> {:error, max(1, ceil((cost - have) / rate / 1000))}
          # a slower process must not move `last` back and refill the interval twice
          swap(key, tokens, last, have - cost, max(now, last)) -> :ok
          true -> take_milli(key, cost, rate, burst)
        end
    end
  end

  defp swap(key, tokens, last, new_tokens, now) do
    ms = [{{:"$1", tokens, last}, [{:"=:=", :"$1", {:const, key}}], [{{:"$1", new_tokens, now}}]}]
    :ets.select_replace(@table, ms) == 1
  end

  defp now, do: System.monotonic_time(:millisecond)
end

defmodule Ket.Users.Identity do
  @moduledoc """
  Identity resolution (02 §8). A user id is derived, never looked up (`Ket.ID.derive_user/3`, 02 §8.1); merges are
  `user_id_overrides` rows in ClickHouse, which queries apply with `ket_canon()` (dictionary over the
  latest-version view, spike S-I1) and per-user paths with `canonical/2`.

  Processing (02 §8.3): `process/3` runs post-ack on the accepted `$identify` / `$create_alias` events. Ops are
  serialized per partition `phash2(from_id, 32)` of the env (shard key `{env_id, {:identity, p}}`, routed by
  `Ket.Shard`). `from_id` is the derived id of the anonymous id (or of the previous user for user merges), so this is
  the plan's per-anonymous-id partitioning with one rule for every op. Rules (02 §8.2):

    * `$identify` (anonymous A, app user U): `a(A) -> canonical(u(U))` unless `a(A)` already maps to another user:
      then nothing is merged and the result is `:conflict` (`identify_conflict`, telemetry
      `[:ket, :identity, :conflict]`); the SDK must `reset()` on logout (OD-41).
    * `$create_alias` (new N, `properties.$previous_id` P): with a public key, or when P is the event's anonymous
      id, P is an anonymous id and the identify rule applies (reason `alias`). With a secret key and any other P, both
      are app users: `canonical(u(P)) -> canonical(u(N))`, the same as `merge/4`.
    * User merges work on canonical ids, so a merge into a user already merged the other way is `:exists`, never a
      cycle, and every id pointing at the merged user is rewritten (`chain_flatten`): `to_user_id` is never itself
      overridden and queries need one dictionary hop.

  Unverified traffic (01 §4.7): merges from pk events without a verified user token still happen; the `$identify`
  event itself carries `identity_verified = 0` for filtering. An event's flag is ctx `key_kind: :sk` (verified by
  definition) or its 14th element `identity_verified` (`t:Ket.Ingest.event/0`); results carry it.

  Per-user state: each new mapping `from -> to` is followed by `Ket.Shard.merge_user/4` and `Ket.UserKV.merge/4`
  (idem `idn:<from><to>`), after the caller's app DB transaction commits. Shortcut: a crash between the override
  write and these merges leaves `from`'s shard state unmerged (a replay sees the override and skips them).

  Shed and loss: a partition over the shard's 10k queue answers `unavailable`; `process/3` then drops the ops
  (telemetry `[:ket, :identity, :shed]`) and `replay/3` (the reconcile backstop, 02 §8.3 step 3) redoes them from
  the stored events. Re-processing is idempotent: an existing mapping is `:exists` and writes nothing.
  """
  require Logger

  alias Ket.{Error, Shard}
  alias Ket.Users.Identity.{Hot, Owner, Store}

  @partitions 32
  @max_hops 8
  @events ["$identify", "$create_alias"]

  @type status :: :merged | :exists | :conflict
  @type result :: %{status: status(), from: String.t(), to: String.t(), verified: boolean()}

  @doc """
  Applies the identity events among `events` (normalized tuples, `t:Ket.Ingest.event/0`) of a batch accepted with
  `ctx` (`key_kind: :pk | :sk`). Returns one result per identity op, in event order.
  """
  @spec process(String.t(), [tuple()], map()) :: {:ok, [result()]} | {:error, Error.t()}
  def process(env_id, events, ctx) do
    trusted = ctx[:key_kind] == :sk

    ops = for ev <- events, op = op(env_id, ev, trusted, ctx[:replay] == true), do: op

    # a node without ClickHouse pools (tests, a misconfiguration) has nowhere to write overrides
    if ops == [] or not Store.available?() do
      {:ok, []}
    else
      with {:error, e} = error <- run(env_id, ops) do
        :telemetry.execute([:ket, :identity, :shed], %{count: length(ops)}, %{env_id: env_id})

        Logger.warning(
          "ket identity: dropped #{length(ops)} ops (#{e.code}); replay repairs them"
        )

        error
      end
    end
  end

  @doc "Merges app user `from` into app user `to` (Op `users.merge`; the rule of a secret-key alias)."
  @spec merge(String.t(), String.t(), String.t()) :: {:ok, result()} | {:error, Error.t()}
  def merge(env_id, from, to) do
    with {:ok, _} <- env_bin(env_id),
         {:ok, f} <- usr_bin(from),
         {:ok, t} <- usr_bin(to),
         {:ok, [r]} <-
           run(env_id, [
             %{kind: :user, reason: :merge, from: f, to: t, from_distinct: "", verified: true}
           ]),
         do: {:ok, r}
  end

  @doc """
  The canonical id of `user_id` (02 §8.5: `ctx.user`, profiles, KV): the hot map, else one ClickHouse read (cached;
  a missing override for 60 s). Callers fall back to `user_id` on error.
  """
  @spec canonical(String.t(), String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def canonical(env_id, user_id) do
    with {:ok, env} <- env_bin(env_id), {:ok, id} <- usr_bin(user_id) do
      {:ok, usr(resolve(env, id, 0))}
    end
  catch
    kind, reason -> unavailable(kind, reason)
  end

  defp resolve(env, id, hops) do
    case cached(env, [id]) do
      %{^id => {to, _}} when to != nil and hops < @max_hops -> resolve(env, to, hops + 1)
      _ -> id
    end
  end

  @doc "`canonical` and every id merged into it (02 §8.5 per-user reads: `user_id IN (set)`)."
  @spec merged_ids(String.t(), String.t()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def merged_ids(env_id, canonical) do
    with {:ok, env} <- env_bin(env_id), {:ok, id} <- usr_bin(canonical) do
      {:ok, [canonical | env |> Store.pointing_to!([id]) |> Map.keys() |> Enum.map(&usr/1)]}
    end
  catch
    kind, reason -> unavailable(kind, reason)
  end

  @doc "Drops `user_ids` from the hot map on every connected node; call after writing rows outside this module (unmerge)."
  @spec invalidate(String.t(), [String.t()]) :: :ok
  def invalidate(env_id, user_ids) do
    {:ok, env} = env_bin(env_id)
    ids = for u <- user_ids, {:ok, b} <- [usr_bin(u)], do: b
    :erpc.multicall([node() | Node.list()], Hot, :delete, [env, ids], 5_000)
    overrides_changed(env_id)
  end

  # insight results over unique users are stale now (`Ket.Insights.Cache` overrides_epoch, 02 §10.8)
  defp overrides_changed(env_id),
    do: Phoenix.PubSub.broadcast(Ket.PubSub, "insights:overrides", {:overrides_changed, env_id})

  @doc "The envs with identity events received in `[since_ms, until_ms)` (the reconcile job's work list)."
  @spec identity_envs(integer(), integer()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def identity_envs(since_ms, until_ms) do
    {:ok, for(env <- Store.identity_envs!(since_ms, until_ms), do: Ket.ID.encode("env", env))}
  catch
    kind, reason -> unavailable(kind, reason)
  end

  @doc """
  Reconcile backstop (02 §8.3 step 3): re-processes the identity events received in `[since_ms, until_ms)`.
  The events row does not record the key kind, so an alias whose previous id is not the event's anonymous id
  (a secret-key merge of two app users) is skipped; redo it with `users.merge`.
  Run every 5 minutes for every env with identity events by `Ket.Users.Jobs.Reconcile`.
  """
  @spec replay(String.t(), integer(), integer()) :: {:ok, [result()]} | {:error, Error.t()}
  def replay(env_id, since_ms, until_ms) do
    with {:ok, env} <- env_bin(env_id) do
      events =
        for [name, anon, app, props, verified] <- Store.identity_events!(env, since_ms, until_ms),
            do:
              {name, 0, blank(anon), blank(app), nil, nil, 0, nil, props, nil, nil, [], [],
               verified == 1}

      process(env_id, events, %{key_kind: :pk, replay: true})
    end
  catch
    kind, reason -> unavailable(kind, reason)
  end

  # -- events to ops

  defp op(env_id, ev, trusted, replay?) when elem(ev, 0) in @events do
    verified = trusted or elem(ev, 13) == true

    case {elem(ev, 0), elem(ev, 2), elem(ev, 3)} do
      {"$identify", anon, app} when is_binary(anon) and is_binary(app) ->
        new_op(env_id, :anon, :identify, {:anonymous, anon}, app, verified)

      {"$create_alias", anon, new} when is_binary(new) ->
        case alias_from(previous_id(elem(ev, 8)), anon, trusted, replay?) do
          {kind, from} -> new_op(env_id, kind, :alias, from, new, verified)
          nil -> nil
        end

      _ ->
        nil
    end
  end

  defp op(_env_id, _ev, _trusted, _replay?), do: nil

  defp alias_from(nil, _anon, _trusted, _replay?), do: nil
  defp alias_from(anon, anon, _trusted, _replay?), do: {:anon, {:anonymous, anon}}
  defp alias_from(prev, _anon, true, _replay?), do: {:user, {:app_user, prev}}
  defp alias_from(_prev, _anon, _trusted, true), do: nil
  defp alias_from(prev, _anon, _trusted, _replay?), do: {:anon, {:anonymous, prev}}

  defp new_op(env_id, kind, reason, {from_kind, from}, to, verified) do
    %{
      kind: kind,
      reason: reason,
      from: derive(env_id, from_kind, from),
      to: derive(env_id, :app_user, to),
      from_distinct: from,
      verified: verified
    }
  end

  defp previous_id(props) when is_binary(props) do
    case :json.decode(props) do
      %{"$previous_id" => p} when is_binary(p) and p != "" -> p
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  defp previous_id(_), do: nil

  # -- running ops on their partitions

  defp run(env_id, ops) do
    {:ok, env} = env_bin(env_id)
    ops = ops |> Enum.with_index() |> Enum.map(fn {op, i} -> Map.put(op, :i, i) end)
    by_i = Map.new(ops, &{&1.i, &1})

    ops
    |> Enum.group_by(&:erlang.phash2(&1.from, @partitions))
    |> Enum.reduce_while({:ok, []}, fn {p, ops}, {:ok, acc} ->
      case run_partition(env_id, env, p, ops) do
        {:ok, results} -> {:cont, {:ok, results ++ acc}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, results |> Enum.sort() |> Enum.map(&result(env_id, by_i, &1))}
      error -> error
    end
  end

  defp run_partition(env_id, env, p, ops) do
    known = cached(env, Enum.flat_map(ops, &[&1.from, &1.to]))
    op = {Owner, :run, [env, ops, known]}

    with {:ok, results, merges} <- Shard.run({env_id, {:identity, p}}, op, safe: true) do
      # shard merges are durable app DB writes: never inside the caller's transaction (SQLite has one writer)
      Ket.Repo.after_commit(fn -> merge_states(env_id, merges) end)

      {:ok, results}
    end
  catch
    kind, reason -> unavailable(kind, reason)
  end

  defp result(env_id, by_i, {i, status, from, to}) do
    if status == :conflict,
      do: :telemetry.execute([:ket, :identity, :conflict], %{count: 1}, %{env_id: env_id})

    %{status: status, from: usr(from), to: usr(to), verified: by_i[i].verified}
  end

  defp merge_states(env_id, merges) do
    if merges != [], do: overrides_changed(env_id)

    for {from, to} <- merges do
      idem = "idn:" <> Base.encode16(from) <> Base.encode16(to)
      {f, t} = {usr(from), usr(to)}

      with :ok <- Shard.merge_user(env_id, f, t, idem: idem),
           :ok <- Ket.UserKV.merge(env_id, f, t, idem: idem) do
        :ok
      else
        {:error, e} -> Logger.warning("ket identity: user state merge failed (#{e.code})")
      end
    end
  end

  # hot map hits, plus one ClickHouse read for the misses (then cached): `id => {to | nil, version}`
  defp cached(env, ids) do
    {hits, misses} =
      ids
      |> Enum.uniq()
      |> Enum.reduce({%{}, []}, fn id, {hits, misses} ->
        case Hot.get(env, id) do
          :miss -> {hits, [id | misses]}
          hit -> {Map.put(hits, id, hit), misses}
        end
      end)

    fetched = Store.latest!(env, misses)

    Enum.reduce(misses, hits, fn id, acc ->
      {to, v, _} = Map.get(fetched, id, {nil, 0, ""})
      Hot.put_fetched(env, id, to, v)
      Map.put(acc, id, {to, v})
    end)
  end

  # -- ids

  defp derive(env_id, kind, distinct) do
    {:ok, bin} = Ket.ID.decode(Ket.ID.derive_user(env_id, kind, distinct), "usr")
    bin
  end

  defp env_bin(env_id) do
    case Ket.ID.decode(env_id, "env") do
      {:ok, b} -> {:ok, b}
      :error -> {:error, Error.new(:invalid_id, "env_id must be an env_ id")}
    end
  end

  defp usr_bin(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, b} -> {:ok, b}
      :error -> {:error, Error.new(:invalid_id, "user ids must be usr_ ids")}
    end
  end

  defp usr(bin), do: Ket.ID.encode("usr", bin)

  defp blank(""), do: nil
  defp blank(s), do: s

  # the reason may carry SQL or ids: log only its kind
  defp unavailable(kind, reason) do
    what =
      if kind == :error, do: inspect(Exception.normalize(:error, reason).__struct__), else: kind

    Logger.warning("ket identity: clickhouse failed (#{what})")
    {:error, Error.new(:unavailable, "identity store unavailable")}
  end
end

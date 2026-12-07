defmodule Ket.Messaging.Audience do
  @moduledoc """
  Broadcast audiences (22 §4.1, R-41, #417): who a broadcast's `broadcast.audience` block names, resolved on the
  analytics backend in one statement.

      %{"include" => [part], "match" => "any" | "all", "exclude" => [part],
        "where" => kex | nil, "limit" => n | nil, "sample_seed" => seed | nil}

  Parts: `%{"cohort" => coh_ id or key}` (`cohort_members`, static, dynamic and lifecycle cohorts),
  `%{"list" => aul_ id}` (`audience_list_members` of the list's current import) and `%{"filter" => [rule]}` (user
  property rules of the insight filter model, `%{"prop", "op", "value"}`, all of which must hold; compiled by
  `Ket.Query.Filter` like cohort rules). `include` parts combine with `match` (`any` union, `all` intersection),
  then every `exclude` part is removed, then `limit` keeps a deterministic sample: the users ordered by the lowercase
  hex MD5 of `"<seed>:<user uuid>"` (the same order on ClickHouse, DuckDB and Doris; `Ket.Analytics.Dialect.md5_hex/1`).
  The universe is the env's known users (`users`), canonical (`ket_canon`), so a merged user counts once and a list
  row of a merged-away id lands on its canonical user. `where` (KEX over the server context) is not part of the SQL:
  the `send_broadcast` node checks it per recipient at send (`suppressed:audience`).

  Limits (22 §26): at most 20 parts in all, 20 rules per filter part, an audience of at most 10 000 000.

  `check/2` validates and normalizes a block for an env; `sql/3` builds the member SELECT; `count/3` (total and per
  part), `page/4` (keyset over the canonical user id, `usr_` ids) and `sample/4` run it. Analytics options as
  `Ket.Cohorts`: `opts` `:conn`, `:database`, `:canon_fn`, else `config :ket, Ket.Messaging.AudienceLists, ch:,
  database:, canon_fn:` (tests), else the `:read` pool and the install's database.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Messaging.AudienceList
  alias Ket.Messaging.Journeys.Graph
  alias Ket.Query.{Ctx, Executor, Filter, Limits, Params}

  @max_parts 20
  @max_rules 20
  @max_audience 10_000_000
  @page 1_000
  # a broadcast plan job's 50 chunks of 1000, read with one audience query
  @max_page 50_000

  @doc "The most recipients one run may have."
  def max_audience, do: @max_audience

  # --- check --------------------------------------------------------------------------------------------------------

  @doc """
  Validates audience `a` for environment `env` (`%{id, project_id}`): `{:ok, normalized}` (string keys, cohort keys
  resolved to `coh_` ids) or `{:error, field, message}` (`field` under `audience`).
  """
  @spec check(map(), term()) :: {:ok, map()} | {:error, String.t(), String.t()}
  def check(env, a) when is_map(a) do
    a = a |> Jason.encode!() |> Jason.decode!()
    include = a["include"]
    exclude = a["exclude"] || []

    with :ok <- known(a),
         :ok <- parts_shape(include, exclude),
         :ok <- one_of(a["match"] || "any", ~w(any all), "match"),
         {:ok, inc} <- parts(env, include, "include"),
         {:ok, exc} <- parts(env, exclude, "exclude"),
         :ok <- where(a["where"]),
         :ok <- limit(a["limit"]),
         :ok <- seed(a["sample_seed"]) do
      {:ok,
       %{
         "include" => inc,
         "match" => a["match"] || "any",
         "exclude" => exc,
         "where" => a["where"],
         "limit" => a["limit"],
         "sample_seed" => a["sample_seed"]
       }}
    end
  end

  def check(_env, _), do: {:error, "audience", "must be an object with include parts"}

  defp known(a) do
    case Map.keys(a) -- ~w(include match exclude where limit sample_seed) do
      [] -> :ok
      [k | _] -> {:error, k, "unknown audience field"}
    end
  end

  defp parts_shape(inc, exc) when is_list(inc) and is_list(exc) do
    cond do
      inc == [] -> {:error, "include", "at least one part"}
      length(inc) + length(exc) > @max_parts -> {:error, "include", "at most #{@max_parts} parts"}
      true -> :ok
    end
  end

  defp parts_shape(_, _), do: {:error, "include", "include and exclude are lists of parts"}

  defp one_of(v, allowed, field) do
    if v in allowed, do: :ok, else: {:error, field, "one of #{Enum.join(allowed, ", ")}"}
  end

  defp parts(env, list, field) do
    list
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {p, i}, {:ok, acc} ->
      case part(env, p) do
        {:ok, p} -> {:cont, {:ok, [p | acc]}}
        {:error, msg} -> {:halt, {:error, "#{field}.#{i}", msg}}
      end
    end)
    |> case do
      {:ok, ps} -> {:ok, Enum.reverse(ps)}
      e -> e
    end
  end

  defp part(env, %{"cohort" => ref} = p) when map_size(p) == 1 and is_binary(ref) do
    case Enum.find(Ket.Cohorts.list(env.project_id), &(&1.id == ref or &1.key == ref)) do
      nil -> {:error, "cohort #{inspect(ref)} not found"}
      c -> {:ok, %{"cohort" => c.id}}
    end
  end

  defp part(env, %{"list" => "aul_" <> _ = id} = p) when map_size(p) == 1 do
    case Repo.one(
           from(l in AudienceList,
             where: l.id == ^id and l.env_id == ^env.id and is_nil(l.deleted_at),
             select: l.id
           )
         ) do
      nil -> {:error, "audience list #{id} not found in this environment"}
      id -> {:ok, %{"list" => id}}
    end
  rescue
    Ecto.Query.CastError -> {:error, "audience list #{id} not found in this environment"}
  end

  defp part(_env, %{"filter" => rules} = p)
       when map_size(p) == 1 and is_list(rules) and rules != [] and length(rules) <= @max_rules do
    rules
    |> Enum.reduce_while({:ok, []}, fn r, {:ok, acc} -> rule_step(rule(r), acc) end)
    |> case do
      {:ok, rs} -> {:ok, %{"filter" => Enum.reverse(rs)}}
      e -> e
    end
  end

  defp part(_env, %{"filter" => rules} = p) when map_size(p) == 1 and is_list(rules),
    do: {:error, "a filter part has 1..#{@max_rules} rules"}

  defp part(_env, _),
    do: {:error, "a part is {cohort: coh_ id or key}, {list: aul_ id} or {filter: [rules]}"}

  defp rule(%{"prop" => prop, "op" => op} = r) when is_binary(prop) and is_binary(op) do
    case Filter.check(filter(r), Limits.defaults()) do
      {:ok, _} -> {:ok, Map.take(r, ~w(prop op value))}
      {:error, e} -> {:error, e.message}
    end
  end

  defp rule(_), do: {:error, "a filter rule is {prop, op, value}"}

  defp filter(r), do: %{scope: "user", prop: r["prop"], op: r["op"], value: r["value"]}

  defp where(nil), do: :ok

  defp where(src) do
    case Graph.kex(src) do
      {:ok, _} -> :ok
      {:error, m} -> {:error, "where", m}
    end
  end

  defp limit(nil), do: :ok
  defp limit(n) when is_integer(n) and n in 1..@max_audience, do: :ok
  defp limit(_), do: {:error, "limit", "1..#{@max_audience} recipients"}

  defp seed(nil), do: :ok
  defp seed(s) when is_integer(s), do: :ok
  defp seed(s) when is_binary(s) and byte_size(s) <= 64, do: :ok
  defp seed(_), do: {:error, "sample_seed", "an integer or a string of at most 64 bytes"}

  @doc "The `aul_` ids an audience reads."
  @spec lists(map()) :: [String.t()]
  def lists(a), do: for(%{"list" => id} <- (a["include"] || []) ++ (a["exclude"] || []), do: id)

  # --- SQL ----------------------------------------------------------------------------------------------------------

  @doc """
  The SELECT of the audience's canonical member ids (column `user_id`, UUID) and its params, the sample applied.
  `imports`: `%{aul_id => import uuid | nil}` (the lists' current imports; nil: an empty list).
  """
  @spec sql(map(), Ctx.t(), map()) :: {String.t(), map()}
  def sql(a, ctx, imports) do
    {where, params} = predicate(a, ctx, imports, Params.new(ctx.env_id, "UTC", ctx.now))
    {sampled(base(ctx, where), a), params.map}
  end

  defp base(ctx, where) do
    """
    SELECT user_id FROM (
      SELECT DISTINCT cu AS user_id
      FROM (SELECT #{ctx.canon_fn}(user_id) AS cu FROM #{ctx.database}.users WHERE env_id = {env:UUID})
    ) WHERE #{where}
    """
  end

  defp sampled(sql, %{"limit" => n} = a) when is_integer(n) do
    d = Ket.Analytics.dialect()
    key = "#{d.md5_hex("concat(#{d.lit(seed_text(a))}, #{d.str("user_id")})")}"
    "SELECT user_id FROM (#{sql}) ORDER BY #{key} LIMIT #{n}"
  end

  defp sampled(sql, _a), do: sql

  defp seed_text(a), do: "#{a["sample_seed"] || 0}:"

  defp predicate(a, ctx, imports, params) do
    {inc, params} = Enum.map_reduce(a["include"], params, &part_sql(&1, ctx, imports, &2))
    {exc, params} = Enum.map_reduce(a["exclude"] || [], params, &part_sql(&1, ctx, imports, &2))
    joiner = if a["match"] == "all", do: " AND ", else: " OR "
    inc_sql = "(" <> Enum.map_join(inc, joiner, &"(#{&1})") <> ")"
    {Enum.join([inc_sql | Enum.map(exc, &"NOT (#{&1})")], " AND "), params}
  end

  @doc false
  # one part's predicate over the canonical `user_id`
  def part_sql(%{"cohort" => id}, ctx, _imports, params) do
    {:ok, f} = Filter.check(%{scope: "cohort", prop: nil, op: "in", value: id}, Limits.defaults())
    Filter.sql(f, ctx, params)
  end

  def part_sql(%{"filter" => rules}, ctx, _imports, params) do
    {preds, params} =
      Enum.map_reduce(rules, params, fn r, p ->
        {:ok, f} = Filter.check(filter(r), Limits.defaults())
        Filter.sql(f, ctx, p)
      end)

    {Enum.map_join(preds, " AND ", &"(#{&1})"), params}
  end

  def part_sql(%{"list" => id}, ctx, imports, params) do
    case imports[id] do
      nil ->
        {"0 = 1", params}

      import_id ->
        {l, params} = Params.bind(params, uuid!(id, "aul"), "UUID")
        {i, params} = Params.bind(params, import_id, "UUID")

        sub = """
        SELECT #{ctx.canon_fn}(user_id) FROM #{ctx.database}.audience_list_members
        WHERE env_id = {env:UUID} AND list_id = #{l} AND import_id = #{i}
        """

        {"user_id IN (#{sub})", params}
    end
  end

  # --- run ----------------------------------------------------------------------------------------------------------

  @doc """
  The audience size: `{:ok, %{audience, include: [n], exclude: [n]}}`, `include`/`exclude` the users each part
  matches on its own (before combining, sampling and `where`).
  """
  @spec count(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def count(env_id, a, opts \\ []) do
    d = Ket.Analytics.dialect()

    with {:ok, st} <- st(env_id, opts) do
      imports = imports(a)
      params = Params.new(st.ctx.env_id, "UTC", st.ctx.now)
      {inc, params} = Enum.map_reduce(a["include"], params, &part_sql(&1, st.ctx, imports, &2))

      {exc, params} =
        Enum.map_reduce(a["exclude"] || [], params, &part_sql(&1, st.ctx, imports, &2))

      {all, params} = predicate(a, st.ctx, imports, params)
      cols = Enum.map_join(inc ++ exc ++ [all], ", ", &d.count_if("(#{&1})"))

      sql = """
      SELECT #{cols} FROM (
        SELECT DISTINCT #{st.ctx.canon_fn}(user_id) AS user_id FROM #{st.ctx.database}.users WHERE env_id = {env:UUID}
      )
      """

      with {:ok, [row]} <- query(st, sql, params.map),
           do: {:ok, counts(a, row, length(inc), length(exc))}
    end
  end

  defp counts(a, row, n_inc, n_exc) do
    {parts, [total]} = row |> Enum.map(&int/1) |> Enum.split(n_inc + n_exc)
    {i, e} = Enum.split(parts, n_inc)
    total = if is_integer(a["limit"]), do: min(total, a["limit"]), else: total
    %{audience: total, include: i, exclude: e}
  end

  defp rule_step({:ok, r}, acc), do: {:cont, {:ok, [r | acc]}}
  defp rule_step({:error, m}, _acc), do: {:halt, {:error, m}}

  @doc """
  One page of members (`usr_` ids ascending by canonical id) after the `usr_` id `after`: `{:ok, %{members, next}}`.
  `opts`: `:limit` (1..#{@max_page}, default #{@page}) plus the analytics options.
  """
  @spec page(String.t(), map(), String.t() | nil, keyword()) ::
          {:ok, %{members: [String.t()], next: String.t() | nil}} | {:error, Error.t()}
  def page(env_id, a, after_id, opts \\ []) do
    n = opts |> Keyword.get(:limit, @page) |> max(1) |> min(@max_page)
    d = Ket.Analytics.dialect()

    with {:ok, st} <- st(env_id, opts),
         {:ok, after_uuid} <- after_uuid(after_id),
         {sql, params} = sql(a, st.ctx, imports(a)),
         page_sql =
           "SELECT #{d.str("user_id")} FROM (#{sql}) WHERE user_id > {after:UUID} ORDER BY user_id LIMIT #{n}",
         {:ok, rows} <- query(st, page_sql, Map.put(params, "after", after_uuid)) do
      ids = for [u] <- rows, do: usr(u)
      {:ok, %{members: ids, next: if(length(ids) == n, do: List.last(ids))}}
    end
  end

  @doc """
  A deterministic sample of at most `n` members (`usr_` ids): the first `n` in the MD5 order of `seed`, the same
  users on every backend. The estimate (`Ket.Messaging.Broadcasts.Estimate`) checks reachability on it.
  """
  @spec sample(String.t(), map(), pos_integer(), keyword()) ::
          {:ok, [String.t()]} | {:error, Error.t()}
  def sample(env_id, a, n, opts \\ []) do
    d = Ket.Analytics.dialect()

    with {:ok, st} <- st(env_id, opts) do
      {sql, params} = sql(a, st.ctx, imports(a))
      key = d.md5_hex("concat(#{d.lit("estimate:")}, #{d.str("user_id")})")
      s = "SELECT #{d.str("user_id")} FROM (#{sql}) ORDER BY #{key} LIMIT #{max(1, n)}"

      with {:ok, rows} <- query(st, s, params), do: {:ok, for([u] <- rows, do: usr(u))}
    end
  end

  @doc "The current import uuid of each list the audience reads (nil for an empty or deleted list)."
  @spec imports(map()) :: %{String.t() => String.t() | nil}
  def imports(a) do
    case lists(a) do
      [] ->
        %{}

      ids ->
        found =
          Repo.all(
            from(l in AudienceList,
              where: l.id in ^ids and is_nil(l.deleted_at),
              select: {l.id, l.current_import}
            )
          )
          |> Map.new()

        Map.new(ids, &{&1, found[&1]})
    end
  end

  # --- analytics plumbing (shared with Ket.Messaging.AudienceLists) -------------------------------------------------

  @doc false
  # `%{conn, ctx}` for env `env_id`: the analytics options of the moduledoc
  @spec st(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def st(env_id, opts) do
    cfg = Application.get_env(:ket, Ket.Messaging.AudienceLists, [])

    with {:ok, ctx} <-
           Ctx.new(
             env_id: env_id,
             database: opts[:database] || cfg[:database] || Ket.Analytics.database(),
             canon_fn: opts[:canon_fn] || cfg[:canon_fn],
             now: opts[:now],
             op: "messaging.audience"
           ) do
      {:ok, %{conn: opts[:conn] || cfg[:ch] || opts[:pool] || :read, ctx: ctx}}
    end
  end

  @doc false
  @spec query(map(), String.t(), map()) :: {:ok, [list()]} | {:error, Error.t()}
  def query(st, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: st.conn, timeout: 300_000) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, %Ket.Analytics.Error{} = e} -> {:error, Executor.map_error(e)}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp after_uuid(nil), do: {:ok, "00000000-0000-0000-0000-000000000000"}

  defp after_uuid(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> {:error, Error.new(:invalid_input, "after must be a usr_ id")}
    end
  end

  @doc false
  def uuid!(id, prefix) do
    {:ok, bin} = Ket.ID.decode(id, prefix)
    Ecto.UUID.load!(bin)
  end

  @doc false
  def usr(uuid), do: Ket.ID.encode("usr", Ecto.UUID.dump!(uuid))

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_float(n), do: trunc(n)
  defp int(n) when is_binary(n), do: String.to_integer(n)
  defp int(_), do: 0
end

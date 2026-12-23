defmodule Ket.Backups.Check do
  @moduledoc """
  What an instance holds, in a form two instances can be compared by (08 §7, 13 §8.8, #124): the report of the
  source before a backup against the report of the restored one, whatever kinds of databases either side runs.

    * `schema`: app-DB and analytics migrations not applied;
    * `vault`: key ids that stored secrets are wrapped with and this instance's keyring or KMS does not have;
    * `tables`: rows per app-DB table of an instance backup (`Ket.Backups.Tables`);
    * `analytics`: rows per base table and an order-independent checksum of all of them (`Migrate.table_digest/2`),
      left out above `:checksum_max` rows;
    * `flags`: per environment, a digest of every flag evaluated for fixed made-up users at `now`;
    * `scripts`: per live deployment, its version, a digest of its handlers and whether its bundle is stored and intact.

  `ket backup check [--against <file>]` runs it with Ket stopped; the restore drill compares the two.
  """

  alias Ket.Analytics.Migrate
  alias Ket.Backups.{Restore, Tables}
  alias Ket.Backups.Restore.Loader
  alias Ket.Flags.{Eval, Payload, Store}
  alias Ket.Migrate.AppDB.{Conn, Copy}
  alias Ket.Scripts.{Bundles, Deployments}
  alias Ket.Tenancy

  @checksum_max 1_000_000

  # a restore writes its own rows here (its audit entry, the events it announces, the maintenance state)
  @grows ~w(audit_entries instance_settings oban_jobs webhook_deliveries)

  @users 50
  @countries ~w(IT US BR JP)
  @plans ~w(free pro enterprise)

  @doc """
  The report of the instance this process is connected to; `side` is its analytics database (nil: not checked).
  Options: `:now` (ms, the time flags are evaluated at), `:checksum_max` (rows; 0: counts only), `:app` (another app
  DB of the boot repo's kind; tests).
  """
  @spec report(Migrate.side() | nil, keyword) :: map
  def report(side, opts \\ []) do
    conn = opts[:app] || Restore.live_conn()
    Loader.on(conn, fn -> report(conn, side, opts) end)
  end

  defp report(conn, side, opts) do
    now = opts[:now] || System.os_time(:millisecond)
    tables = Map.filter(Conn.tables(conn), fn {t, _} -> Tables.included?(t, :instance) end)

    %{
      "now" => now,
      "schema" => %{
        "app_db" => pending(Conn.pending(conn)),
        "analytics" => analytics_pending(side)
      },
      "vault" => %{"missing_keys" => missing_keys(conn, tables)},
      "tables" => Map.new(tables, fn {t, _} -> {t, Copy.count(conn, t, Tables.filter(t))} end),
      "analytics" => analytics(side, opts[:checksum_max] || @checksum_max),
      "flags" => flags(now),
      "scripts" => scripts()
    }
  end

  @doc "What is wrong with an instance by its own report: empty when it is ready to serve."
  @spec problems(map) :: [String.t()]
  def problems(report) do
    for(
      {db, [_ | _] = v} <- report["schema"],
      do: "#{db}: #{length(v)} schema migrations pending"
    ) ++
      for({db, e} when is_binary(e) <- report["schema"], do: "#{db}: #{e}") ++
      for(
        k <- report["vault"]["missing_keys"],
        do: "stored secrets need the encryption key #{k}: add it to KET_ENCRYPTION_KEYS"
      ) ++
      for(
        {t, %{"error" => e}} <- report["analytics"] || %{},
        do: "analytics #{t} cannot be read: #{e}"
      ) ++
      for(
        {name, %{"bundle" => false}} <- report["scripts"],
        do: "script #{name}: its bundle is missing or damaged in the object storage"
      )
  end

  @doc "How `actual` differs from the `expected` report (both as JSON decodes them): empty when nothing was lost."
  @spec compare(map, map) :: [String.t()]
  def compare(expected, actual) do
    rows =
      for {t, n} <- expected["tables"], m = actual["tables"][t], not same_rows?(t, n, m) do
        "#{t}: #{n} rows expected, #{m} found"
      end

    missing = Map.keys(expected["tables"]) -- Map.keys(actual["tables"])

    rows ++
      for(t <- missing, do: "#{t}: the table is missing") ++
      differs("analytics", expected["analytics"], actual["analytics"]) ++
      differs("flag evaluations of", expected["flags"], actual["flags"]) ++
      differs("script", expected["scripts"], actual["scripts"])
  end

  defp same_rows?(t, n, m) when t in @grows, do: m >= n
  defp same_rows?(_t, n, m), do: m == n

  @doc "The analytics tables of a report that were counted but not compared by checksum (above `:checksum_max` rows)."
  @spec only_counted(map) :: [String.t()]
  def only_counted(report) do
    for({t, %{"rows" => _, "checksum" => nil}} <- report["analytics"] || %{}, do: t)
    |> Enum.sort()
  end

  # nil: that part was not checked on one of the sides
  defp differs(_what, nil, _), do: []
  defp differs(_what, _, nil), do: []

  defp differs(what, a, b) do
    for k <- Enum.uniq(Map.keys(a) ++ Map.keys(b)) |> Enum.sort(), not same?(a[k], b[k]) do
      "#{what} #{k}: #{Jason.encode!(a[k])} expected, #{Jason.encode!(b[k])} found"
    end
  end

  # a table above one side's --checksum-max has only a count
  defp same?(%{"rows" => n, "checksum" => a}, %{"rows" => n, "checksum" => b})
       when a == nil or b == nil,
       do: true

  defp same?(a, b), do: a == b

  # --- parts --------------------------------------------------------------------------------------------------------

  defp pending({:ok, versions}), do: versions
  defp pending({:error, message}), do: message

  defp analytics_pending(nil), do: []
  defp analytics_pending(side), do: pending(Migrate.pending(side))

  # every `kid` or `…_kid` column names the key its row is sealed with: an environment's own data key, or the vault's
  defp missing_keys(conn, tables) do
    kids =
      for {t, %{columns: cols}} <- tables,
          {c, _} <- cols,
          c == "kid" or String.ends_with?(c, "_kid"),
          %{rows: rows} = Conn.query!(conn, distinct(t, c)),
          [kid] <- rows,
          uniq: true,
          do: {t, c, kid}

    own = for {"env_data_keys", "kid", kid} <- kids, do: kid

    for({_, _, kid} <- kids, kid not in own, not Ket.Vault.known?(kid), uniq: true, do: kid)
    |> Enum.sort()
  end

  # table and column names of the live schema, quoted; a destroyed data key (06 §5.9) is never unwrapped again
  defp distinct(t, c) do
    live = if {t, c} == {"env_data_keys", "wrap_kid"}, do: " AND state <> 'destroyed'", else: ""
    c = Conn.quote_id(c)
    "SELECT DISTINCT #{c} FROM #{Conn.quote_id(t)} WHERE #{c} IS NOT NULL#{live}"
  end

  defp analytics(nil, _max), do: nil

  defp analytics(side, max) do
    Map.new(Migrate.base_tables(), fn t ->
      case Migrate.count(side, t) do
        {:ok, n} ->
          {t, %{"rows" => n, "checksum" => if(n <= max, do: Migrate.table_digest(side, t))}}

        {:error, e} ->
          {t, %{"error" => if(is_exception(e), do: Exception.message(e), else: inspect(e))}}
      end
    end)
  end

  defp flags(now) do
    for org <- Tenancy.list_orgs(),
        project <- Tenancy.list_projects(org.id),
        %{id: id} <- Tenancy.list_environments(project.id),
        into: %{} do
      built =
        id |> Store.list_for_payload() |> Payload.build(server: true, env: id, now: now)

      loaded = Eval.load(built.payload)

      results =
        for ctx <- contexts(),
            {key, r} <- loaded |> Eval.evaluate_all(ctx, now: now) |> Enum.sort(),
            do: [key, Eval.Result.json(r)]

      {id, %{"flags" => map_size(loaded.flags), "digest" => digest(results)}}
    end
  end

  # the same users on every run: ids, countries, plans and ages that split rules and rollouts
  defp contexts do
    for i <- 1..@users do
      %{
        "user" => %{
          "id" => "ket-check-#{i}",
          "appId" => "ket-check-#{i}",
          "anonymousId" => "ket-check-anon-#{i}",
          "email" => "user#{i}@example.com",
          "props" => %{"plan" => Enum.at(@plans, rem(i, 3)), "age" => 15 + i}
        },
        "geo" => %{"country" => Enum.at(@countries, rem(i, 4))}
      }
    end
  end

  defp scripts do
    for env_id <- Deployments.live_envs(),
        {:ok, %{hooks: hooks}} <- [Deployments.fetch(env_id)],
        {d, v, s} <- Deployments.active(env_id),
        into: %{} do
      branch = if d.branch == "", do: "", else: "@#{d.branch}"

      {"#{env_id}/#{s.slug}/#{d.track}#{branch}",
       %{
         "version" => v.number,
         "source" => v.source_sha256 && Base.encode16(v.source_sha256, case: :lower),
         "handlers" => hooks |> Map.keys() |> Enum.sort(),
         "bundle" => intact?(v)
       }}
    end
  end

  defp intact?(%{bundle_sha256: nil}), do: nil
  defp intact?(v), do: match?({:ok, _}, Bundles.get(:bundle, v.bundle_sha256))

  defp digest(term),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)
end

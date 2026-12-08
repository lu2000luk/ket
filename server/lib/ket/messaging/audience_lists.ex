defmodule Ket.Messaging.AudienceLists do
  @moduledoc """
  Audience lists (22 §4.2, R-41, #417): `audience_lists` rows (`Ket.Messaging.AudienceList`) and their member
  snapshots on the analytics backend (`audience_list_members`, one per import).

    * `create/2`, `update/3`, `delete/2` (soft; the members go with the next `tick/1`), `get/2`, `page/3`;
      at most #{200} live lists per env.
    * Imports: `upload/3` stores the CSV/XLSX bytes given inline in `Ket.Storage` (sealed kind `audience-lists`), or
      returns a presigned `PUT` link (≤ #{200} MiB, 1 h) for a large file, and queues
      `Ket.Messaging.Jobs.AudienceImport`, which waits for the bytes; `refresh/2` queues a URL list's fetch (HTTPS
      CSV or a Google Sheets "publish to web" CSV link, redirects followed, through `Ket.Egress`). `tick/1` (cron
      every 15 min) refreshes due URL lists (`refresh_s` ≥ 1 h), deletes retired imports after 7 days, the members
      of deleted lists, and unmatched/failed files past their 7 days.
    * `import/1` (the job): parse (`Ket.Messaging.AudienceLists.Parse`), normalize, de-duplicate, match in batches
      of 1 000 (`app_user_id` / `anonymous_id` derive the `usr_` id and must be a known user; `email` and `phone`
      look up the `$email`/`email` and `$phone`/`phone` profile properties; `user_id` is itself), write the members
      (`user_id`, the identifier's hash, the list's extra `columns` as `attrs`), then make the import current. A
      retried job deletes its partial snapshot first. Unmatched and invalid rows go to the unmatched CSV
      (`line,identifier,reason`, 7 days, `unmatched/2` with `pii:read`).
    * `create_profiles` (email and phone lists): each unmatched row becomes a user (anonymous id
      `aul:<hash prefix>`, `$email` / `$phone` and the mapped columns as `$set`) with an attested marketing consent
      record (`$consent`, `source: import`, `policy_version: attested`), through server ingest (`key_id`
      `import:list`); the new users are members at once.
    * `members/3` (a page of a list's current members), `attrs/3` (the `list.<column>` template variables of a set
      of users, for broadcasts).

  Limits (22 §26): a file ≤ #{200} MiB and ≤ #{2_000_000} rows, a URL refresh every hour at most. Test seams:
  `config :ket, Ket.Messaging.AudienceLists, ch:, database:, canon_fn:, emit: fn env_id, events -> ... end,
  fetch: fn url -> {:ok, body} | {:error, reason} end`.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Error, Repo, Storage}
  alias Ket.Messaging.{Audience, AudienceList}
  alias Ket.Messaging.AudienceLists.Parse
  alias Ket.Messaging.Jobs.AudienceImport

  @mib 1_048_576
  @max_bytes 200 * @mib
  @max_rows 2_000_000
  @max_lists 200
  @batch 1_000
  @emit_batch 500
  @keep_s 7 * 86_400
  @upload_ttl_s 3_600
  @max_report 100
  @max_attr 1_024
  @preview_rows 20
  @kind "audience-lists"
  @table "audience_list_members"
  @cols ~w(env_id list_id import_id user_id id_hash attrs added_at)
  @types ["UUID", "UUID", "UUID", "UUID", "String", "Map(String, String)", "DateTime64(3, 'UTC')"]
  # PRESENT | analytics | marketing (06 §5.3.1): the attested choice of a created profile
  @consent 0x4003

  @doc "The byte cap of an upload."
  def max_bytes, do: @max_bytes

  @doc "The row cap of an import."
  def max_rows, do: @max_rows

  # --- definitions --------------------------------------------------------------------------------------------------

  @doc "Creates a list in the target env (`%{org_id, project_id, env_id}`); a URL list's first fetch is queued."
  @spec create(map(), map()) :: {:ok, AudienceList.t()} | {:error, Error.t()}
  def create(target, attrs) do
    live = Repo.aggregate(live(target.env_id), :count)

    if live >= @max_lists do
      {:error, Error.new(:limit_exceeded, "at most #{@max_lists} audience lists per environment")}
    else
      %AudienceList{project_id: target.project_id, env_id: target.env_id}
      |> AudienceList.changeset(attrs)
      |> Repo.insert()
      |> result()
      |> tap(fn
        {:ok, %{source: "url"} = l} -> refresh(target, l.id)
        _ -> :ok
      end)
      |> then(fn
        {:ok, %{source: "url"} = l} -> get(target.env_id, l.id)
        other -> other
      end)
    end
  end

  @doc "Updates a list's name, description, mapping, parser options, URL, refresh and unmatched policy."
  @spec update(map(), String.t(), map()) :: {:ok, AudienceList.t()} | {:error, Error.t()}
  def update(target, id, attrs) do
    with {:ok, l} <- get(target.env_id, id) do
      cs = AudienceList.changeset(l, attrs)

      cs =
        if Ecto.Changeset.changed?(cs, :refresh_s) and l.source == "url",
          do: Ecto.Changeset.put_change(cs, :next_refresh_at, next_refresh(cs, now())),
          else: cs

      cs |> Repo.update() |> result()
    end
  end

  @doc "Deletes a list: broadcasts stop reading it at once, its members are deleted by the next tick."
  @spec delete(map(), String.t()) :: {:ok, AudienceList.t()} | {:error, Error.t()}
  def delete(target, id) do
    with {:ok, l} <- get(target.env_id, id) do
      l
      |> Ecto.Changeset.change(deleted_at: now(), next_refresh_at: nil)
      |> Repo.update()
      |> result()
    end
  end

  @doc "A live list of the env by `aul_` id."
  @spec get(String.t(), String.t()) :: {:ok, AudienceList.t()} | {:error, Error.t()}
  def get(env_id, id) do
    case Repo.one(from(l in live(env_id), where: l.id == ^id)) do
      nil -> not_found()
      l -> {:ok, l}
    end
  rescue
    Ecto.Query.CastError -> not_found()
  end

  defp not_found, do: {:error, Error.new(:not_found, "audience list not found")}

  @doc "A page of the env's live lists by name; filters `source`, `q`."
  @spec page(String.t(), map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, filters, opts) do
    q = live(env_id)
    q = if filters[:source], do: from(l in q, where: l.source == ^filters[:source]), else: q

    q
    |> Repo.Page.search([:name], opts[:q])
    |> Repo.Page.query([asc: :name, asc: :id], opts[:limit], opts[:after])
  end

  defp live(env_id),
    do: from(l in AudienceList, where: l.env_id == ^env_id and is_nil(l.deleted_at))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, %Ecto.Changeset{} = cs}), do: {:error, Error.from_changeset(cs)}

  # --- imports ------------------------------------------------------------------------------------------------------

  @doc """
  Starts an import of an upload list. `attrs`: `content` (the file bytes, CSV text or XLSX) and `filename`, or
  neither for a presigned upload link; mapping fields (`id_column`, `id_kind`, `columns`, `parse`,
  `default_region`, `unmatched_policy`, `consent_basis`) update the list first. `{:ok, list, upload}` with `upload`
  nil or `%{url, expires_at, max_bytes}`.
  """
  @spec upload(map(), String.t(), map()) ::
          {:ok, AudienceList.t(), map() | nil} | {:error, Error.t()}
  def upload(target, id, attrs) do
    mapping =
      Map.take(
        attrs,
        ~w(id_column id_kind columns parse default_region unmatched_policy consent_basis)a
      )

    with {:ok, l} <- get(target.env_id, id),
         :ok <- upload_source(l),
         {:ok, l} <- if(mapping == %{}, do: {:ok, l}, else: update(target, l.id, mapping)),
         :ok <- not_importing(l) do
      import_id = Ecto.UUID.generate()

      ext =
        if is_binary(attrs[:content]) and Parse.xlsx?(attrs[:content]), do: "xlsx", else: "csv"

      key = Storage.key(target, @kind, "#{l.id}/#{import_id}", ext)
      start_upload(l, import_id, key, attrs[:content])
    end
  end

  defp upload_source(%{source: "upload"}), do: :ok

  defp upload_source(_),
    do: {:error, Error.new(:conflict, "a URL list imports its URL: use audience_lists.refresh")}

  defp not_importing(%{status: "importing", import: %{"status" => s}})
       when s in ~w(queued running),
       do: {:error, Error.new(:conflict, "an import of this list is running")}

  defp not_importing(_), do: :ok

  defp start_upload(_l, _import_id, _key, content)
       when is_binary(content) and byte_size(content) > @max_bytes,
       do:
         {:error,
          Error.new(:invalid_input, "the file is larger than 200 MiB", %{field: "content"})}

  defp start_upload(l, import_id, key, content) when is_binary(content) do
    case Storage.put(key, content) do
      {:ok, _} ->
        queued(l, import_id, key)

      {:error, e} ->
        {:error, Error.new(:unavailable, "the file could not be stored (#{inspect(e)})")}
    end
  end

  defp start_upload(l, import_id, key, nil) do
    {:ok, url} = Storage.presign_put(key, @upload_ttl_s, @max_bytes)
    expires = DateTime.add(now(), @upload_ttl_s, :second)
    args = %{"source" => "upload", "key" => key, "wait_until" => DateTime.to_unix(expires)}

    with {:ok, l} <- queue(l, import_id, args, "awaiting_upload"),
         do: {:ok, l, %{url: url, expires_at: expires, max_bytes: @max_bytes}}
  end

  defp queued(l, import_id, key) do
    with {:ok, l} <- queue(l, import_id, %{"source" => "upload", "key" => key}, "queued"),
         do: {:ok, l, nil}
  end

  @doc "Queues a fetch of a URL list now (whatever its schedule)."
  @spec refresh(map(), String.t()) :: {:ok, AudienceList.t()} | {:error, Error.t()}
  def refresh(target, id) do
    with {:ok, l} <- get(target.env_id, id),
         :ok <- url_source(l),
         :ok <- not_importing(l) do
      queue(l, Ecto.UUID.generate(), %{"source" => "url"}, "queued")
    end
  end

  defp url_source(%{source: "url"}), do: :ok

  defp url_source(_),
    do: {:error, Error.new(:conflict, "only a URL list refreshes; upload a file instead")}

  defp queue(l, import_id, args, status) do
    at = now()
    job = AudienceImport.new(Map.merge(args, %{"list_id" => l.id, "import_id" => import_id}))

    Repo.transact_write(fn ->
      {:ok, l} =
        l
        |> Ecto.Changeset.change(
          status: "importing",
          import: %{
            "id" => import_id,
            "status" => status,
            "source" => args["source"],
            "queued_at" => iso(at)
          },
          next_refresh_at: if(l.source == "url", do: next_refresh(l, at), else: l.next_refresh_at)
        )
        |> Repo.update()

      case Oban.insert(job) do
        {:ok, _} -> {:ok, l}
        {:error, _} -> {:error, Error.new(:unavailable, "the import could not be queued")}
      end
    end)
  end

  defp next_refresh(%Ecto.Changeset{} = cs, at),
    do: next_refresh(%{refresh_s: Ecto.Changeset.get_field(cs, :refresh_s)}, at)

  defp next_refresh(%{refresh_s: s}, at) when is_integer(s), do: DateTime.add(at, s, :second)
  defp next_refresh(_l, _at), do: nil

  @doc """
  One `Ket.Messaging.Jobs.AudienceImport`: args `list_id`, `import_id`, `source`, `key` (uploads), `wait_until`
  (unix seconds a presigned upload may still arrive). `:ok`, `{:snooze, s}` while the upload is not there yet, or
  `{:error, message}` (the import is recorded as failed and not retried).
  """
  @spec import(map()) :: :ok | {:snooze, pos_integer()}
  def import(%{"list_id" => id, "import_id" => import_id} = args) do
    case Repo.get(AudienceList, id) do
      %AudienceList{deleted_at: nil, import: %{"id" => ^import_id}} = l -> run_import(l, args)
      _ -> :ok
    end
  end

  defp run_import(l, args) do
    case bytes(l, args) do
      {:wait, s} ->
        {:snooze, s}

      {:ok, bytes} ->
        mark(l, %{"status" => "running", "started_at" => iso(now())})

        case do_import(Repo.get!(AudienceList, l.id), args["import_id"], bytes) do
          {:ok, stats} -> finish(l, args, stats)
          {:error, msg} -> fail(l, args, msg)
        end

      {:error, msg} ->
        fail(l, args, msg)
    end
  end

  defp bytes(_l, %{"source" => "upload", "key" => key} = args) do
    case Storage.get(key) do
      {:ok, bin} when byte_size(bin) > @max_bytes ->
        {:error, "the file is larger than 200 MiB"}

      {:ok, bin} ->
        {:ok, bin}

      {:error, _} ->
        if System.os_time(:second) < (args["wait_until"] || 0),
          do: {:wait, 30},
          else: {:error, "the file was not uploaded in time"}
    end
  end

  defp bytes(l, %{"source" => "url"}), do: fetch(l.url)

  defp fetch(url) do
    case Application.get_env(:ket, __MODULE__, [])[:fetch] do
      f when is_function(f, 1) -> f.(url)
      _ -> http_get(url, 5)
    end
  end

  # list URLs are https only (AudienceList.validate_url): a redirect must stay on https too
  defp redirect("https://" <> _ = url, hops), do: http_get(url, hops)
  defp redirect(_url, _hops), do: {:error, "the list URL redirected to a non-https URL"}

  defp http_get(_url, 0), do: {:error, "too many redirects"}

  defp http_get(url, hops) do
    opts =
      Ket.Messaging.egress_opts() ++ [max_body: @max_bytes, overflow: :error, timeout: 120_000]

    case Ket.Egress.request("GET", url, [{"accept", "text/csv, */*"}], "", opts) do
      {:ok, %{status: s, body: body}} when s in 200..299 ->
        {:ok, body}

      {:ok, %{status: s, headers: h}} when s in [301, 302, 303, 307, 308] ->
        case List.keyfind(h, "location", 0) do
          {_, loc} -> redirect(URI.merge(url, loc) |> to_string(), hops - 1)
          nil -> {:error, "HTTP #{s} without a location"}
        end

      {:ok, %{status: s}} ->
        {:error, "HTTP #{s} from the list URL"}

      {:error, :too_large} ->
        {:error, "the file is larger than 200 MiB"}

      {:error, reason} ->
        {:error, "the list URL could not be fetched (#{inspect(reason)})"}
    end
  end

  defp mark(l, changes) do
    imp = Map.merge(Repo.get!(AudienceList, l.id).import || %{}, changes)
    Repo.update_all(from(x in AudienceList, where: x.id == ^l.id), set: [import: imp])
  end

  defp fail(l, args, msg) do
    Logger.warning("audience list #{l.id}: import failed: #{msg}")
    st_delete(l, args["import_id"])
    file = args["key"]
    expires = iso(DateTime.add(now(), @keep_s, :second))

    imp =
      Map.merge(Repo.get!(AudienceList, l.id).import || %{}, %{
        "status" => "failed",
        "error" => msg,
        "finished_at" => iso(now()),
        "file_key" => file,
        "file_expires_at" => file && expires
      })

    status = if l.current_import, do: "ready", else: "failed"

    Repo.update_all(from(x in AudienceList, where: x.id == ^l.id),
      set: [import: imp, status: status, updated_at: now()]
    )

    :ok
  end

  defp finish(l, args, stats) do
    fresh = Repo.get!(AudienceList, l.id)
    at = now()
    if is_binary(args["key"]), do: Storage.delete(args["key"])

    retired =
      if fresh.current_import,
        do: [%{"id" => fresh.current_import, "at" => iso(at)} | fresh.retired || []],
        else: fresh.retired || []

    imp =
      Map.merge(fresh.import || %{}, stats)
      |> Map.merge(%{"status" => "done", "finished_at" => iso(at)})

    Repo.update_all(from(x in AudienceList, where: x.id == ^l.id),
      set: [
        import: imp,
        current_import: args["import_id"],
        size: stats["members"],
        status: "ready",
        retired: retired,
        updated_at: at
      ]
    )

    :ok
  end

  # parse, match, write: the counts for `import`, or {:error, message}
  defp do_import(l, import_id, bytes) do
    opts = %{
      delimiter: l.parse["delimiter"],
      encoding: l.parse["encoding"],
      sheet: l.parse["sheet"] || 1,
      header: l.parse["header"],
      id_column: l.id_column,
      id_kind: l.id_kind,
      default_region: l.default_region
    }

    with {:ok, p} <- Parse.read(bytes, opts),
         {:ok, idx} <- id_index(p.columns, l.id_column),
         {:ok, st} <- Audience.st(l.env_id, pool: :batch) do
      st_delete(l, import_id)

      ctx = %{
        l: l,
        import_id: import_id,
        idx: idx,
        cols: attr_index(p.columns, l.columns),
        st: st
      }

      acc = %{
        rows: 0,
        invalid: 0,
        dup: 0,
        matched: 0,
        unmatched: 0,
        created: 0,
        report: [],
        seen: MapSet.new(),
        out: []
      }

      result =
        p.rows
        |> Stream.chunk_every(@batch)
        |> Enum.reduce_while({:ok, acc}, fn chunk, {:ok, acc} -> batch(ctx, chunk, acc) end)

      with {:ok, acc} <- result,
           {:ok, members} <- member_count(st, l, import_id),
           {:ok, file} <- unmatched_file(l, import_id, Enum.sort_by(acc.out, &hd/1)) do
        {:ok,
         Map.merge(file, %{
           "format" => p.format,
           "encoding" => p.encoding,
           "delimiter" => p.delimiter,
           "header" => p.header,
           "columns" => p.columns,
           "rows" => acc.rows,
           "matched" => acc.matched,
           "unmatched" => acc.unmatched,
           "duplicates" => acc.dup,
           "invalid" => acc.invalid,
           "created" => acc.created,
           "members" => members,
           "invalid_rows" => Enum.reverse(acc.report)
         })}
      else
        {:error, %Error{message: m}} -> {:error, m}
        {:error, m} -> {:error, m}
      end
    else
      {:error, %Error{message: m}} -> {:error, m}
      {:error, m} -> {:error, m}
    end
  end

  defp id_index(columns, col) do
    case Parse.column_index(columns, col) do
      nil ->
        {:error, "no column #{inspect(col)} in the file (columns: #{Enum.join(columns, ", ")})"}

      i ->
        {:ok, i}
    end
  end

  defp attr_index(columns, wanted) do
    for c <- wanted || [], i = Parse.column_index(columns, c), i != nil, do: {c, i}
  end

  defp batch(ctx, chunk, acc) do
    if acc.rows + length(chunk) > @max_rows do
      {:halt, {:error, "more than #{@max_rows} rows"}}
    else
      {valid, acc} = Enum.reduce(chunk, {[], acc}, &row(ctx, &1, &2))

      case match_and_write(ctx, Enum.reverse(valid), acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        {:error, _} = e -> {:halt, e}
      end
    end
  end

  defp row(ctx, {line, cells}, {valid, acc}) do
    acc = %{acc | rows: acc.rows + 1}
    raw = Enum.at(cells, ctx.idx, "")

    if Parse.unclosed?(cells),
      do: {valid, invalid(acc, line, text(raw), "unbalanced quotes")},
      else: normalized(ctx, {line, cells, raw}, {valid, acc})
  end

  defp normalized(ctx, {line, cells, raw}, {valid, acc}) do
    case Parse.normalize(ctx.l.id_kind, raw, ctx.l.default_region) do
      {:ok, v} -> keep(ctx, {line, cells, v}, {valid, acc})
      {:error, reason} -> {valid, invalid(acc, line, raw, reason)}
    end
  end

  # the first row of an identifier wins, later ones are duplicates
  defp keep(ctx, {line, cells, v}, {valid, acc}) do
    if MapSet.member?(acc.seen, v),
      do: {valid, %{acc | dup: acc.dup + 1}},
      else: {[{line, v, attrs(ctx, cells)} | valid], %{acc | seen: MapSet.put(acc.seen, v)}}
  end

  defp text({:unclosed, s}), do: s
  defp text(s), do: s

  defp invalid(acc, line, raw, reason) do
    report =
      if length(acc.report) < @max_report,
        do: [%{"line" => line, "reason" => reason} | acc.report],
        else: acc.report

    %{acc | invalid: acc.invalid + 1, report: report, out: [[line, text(raw), reason] | acc.out]}
  end

  defp attrs(ctx, cells) do
    for {name, i} <- ctx.cols, into: %{} do
      v = cells |> Enum.at(i, "") |> text() |> String.trim()
      {name, if(byte_size(v) > @max_attr, do: binary_part(v, 0, @max_attr), else: v)}
    end
  end

  defp match_and_write(_ctx, [], acc), do: {:ok, acc}

  defp match_and_write(ctx, rows, acc) do
    with {:ok, found} <- match(ctx, Enum.map(rows, &elem(&1, 1))),
         {matched, unmatched} = Enum.split_with(rows, fn {_, v, _} -> Map.has_key?(found, v) end),
         {created, unmatched} = maybe_create(ctx, unmatched),
         :ok <-
           write_members(ctx, for({_, v, a} <- matched, u <- found[v], do: {u, v, a}) ++ created) do
      out = for {line, v, _} <- unmatched, do: [line, v, "no matching user"]

      {:ok,
       %{
         acc
         | matched: acc.matched + length(matched),
           unmatched: acc.unmatched + length(unmatched),
           created: acc.created + length(created),
           out: Enum.reverse(out) ++ acc.out
       }}
    end
  end

  # normalized value -> [user uuid]
  defp match(ctx, values) do
    d = Ket.Analytics.dialect()
    db = ctx.st.ctx.database
    env = ctx.st.ctx.env_id

    case ctx.l.id_kind do
      kind when kind in ~w(app_user_id anonymous_id user_id) ->
        by_id = Map.new(values, &{uuid_of(ctx.l.env_id, kind, &1), &1})

        sql = """
        SELECT DISTINCT #{d.str("user_id")} FROM #{db}.users
        WHERE env_id = {env:UUID} AND #{d.in_list("user_id", "{us:Array(UUID)}")}
        """

        with {:ok, rows} <- Audience.query(ctx.st, sql, %{"env" => env, "us" => Map.keys(by_id)}),
             do: {:ok, Map.new(for([u] <- rows, do: {by_id[u], [u]}))}

      kind ->
        keys = if kind == "email", do: ["$email", "email"], else: ["$phone", "phone"]
        value = d.json_string("value")
        norm = if kind == "email", do: d.lower(value), else: value

        sql = """
        SELECT DISTINCT #{d.str("user_id")}, #{norm} FROM #{d.final("#{db}.user_properties")}
        WHERE env_id = {env:UUID} AND #{d.in_list("key", "{ks:Array(String)}")} AND is_deleted = 0
          AND #{d.in_list(norm, "{vs:Array(String)}")}
        """

        with {:ok, rows} <-
               Audience.query(ctx.st, sql, %{"env" => env, "ks" => keys, "vs" => values}) do
          {:ok, rows |> Enum.group_by(&Enum.at(&1, 1), &hd/1)}
        end
    end
  end

  defp uuid_of(_env_id, "user_id", v), do: Audience.uuid!(v, "usr")

  defp uuid_of(env_id, kind, v) do
    k = if kind == "app_user_id", do: :app_user, else: :anonymous
    env_id |> Ket.ID.derive_user(k, v) |> Audience.uuid!("usr")
  end

  defp maybe_create(%{l: %{unmatched_policy: "create_profiles", id_kind: kind}} = ctx, rows)
       when kind in ~w(email phone) and rows != [] do
    prop = if kind == "email", do: "$email", else: "$phone"

    made =
      for {_line, v, a} <- rows do
        anon = "aul:" <> binary_part(Parse.id_hash(v), 0, 32)
        {anon, v, a}
      end

    events = Enum.flat_map(made, fn {anon, v, a} -> profile_events(ctx, anon, prop, v, a) end)

    case emit(ctx.l.env_id, events) do
      {:ok, rejected} ->
        # a profile whose $consent or $set event ingest rejected was not created: it stays unmatched
        {bad, ok} =
          rows |> Enum.zip(made) |> Enum.split_with(fn {_, {anon, _, _}} -> anon in rejected end)

        created =
          for {_, {anon, v, a}} <- ok, do: {uuid_of(ctx.l.env_id, "anonymous_id", anon), v, a}

        {created, Enum.map(bad, &elem(&1, 0))}

      :error ->
        {[], rows}
    end
  end

  defp maybe_create(_ctx, rows), do: {[], rows}

  defp profile_events(ctx, anon, prop, v, attrs) do
    ts = System.os_time(:millisecond)
    base = [ctx.l.id, ctx.import_id, v]

    [
      %{
        "event" => "$consent",
        "uuid" => event_uuid(["consent" | base]),
        "ts" => ts,
        "anonymous_id" => anon,
        "consent" => @consent,
        "properties" => %{
          "purposes" => %{"analytics" => true, "marketing" => true},
          "source" => "import",
          "policy_version" => ctx.l.consent_basis || "attested"
        }
      },
      %{
        "event" => "$set",
        "uuid" => event_uuid(["set" | base]),
        "ts" => ts,
        "anonymous_id" => anon,
        "consent" => @consent,
        "properties" => %{"$audience_list" => ctx.l.id},
        "set" => Map.put(attrs, prop, v)
      }
    ]
  end

  defp event_uuid(parts),
    do: :sha256 |> :crypto.hash(Enum.join(parts, "|")) |> binary_part(0, 16) |> Ecto.UUID.load!()

  # {:ok, anonymous ids with a rejected event} | :error
  defp emit(env_id, events) do
    events
    |> Enum.chunk_every(@emit_batch)
    |> Enum.reduce_while({:ok, MapSet.new()}, fn batch, {:ok, bad} ->
      case emitter().(env_id, batch) do
        {:ok, %{rejected: []}} ->
          {:cont, {:ok, bad}}

        {:ok, %{rejected: r}} ->
          Logger.warning("audience list profiles: #{length(r)} events rejected")
          {:cont, {:ok, Enum.reduce(r, bad, &rejected_anon(&1, batch, &2))}}

        other ->
          Logger.warning("audience list profiles not created: #{inspect(other)}")
          {:halt, :error}
      end
    end)
  end

  defp rejected_anon(%{index: i}, batch, bad) when is_integer(i),
    do: MapSet.put(bad, Enum.at(batch, i)["anonymous_id"])

  defp rejected_anon(_r, _batch, bad), do: bad

  defp emitter, do: Application.get_env(:ket, __MODULE__, [])[:emit] || (&append_server/2)

  # server ingest runs where the WAL is: an edge node (this one when it is one, or there is no cluster)
  defp append_server(env_id, events) do
    target =
      case Ket.Cluster.members(:edge) do
        [] -> node()
        nodes -> if node() in nodes, do: node(), else: Enum.random(nodes)
      end

    :erpc.call(
      target,
      Ket.Ingest,
      :append_server,
      [env_id, events, [key_id: "import:list"]],
      60_000
    )
  catch
    kind, e -> {:error, {kind, e}}
  end

  defp write_members(_ctx, []), do: :ok

  defp write_members(ctx, members) do
    at = now()
    env = env_bin(ctx.l.env_id)
    list = id_bin(ctx.l.id)
    imp = Ecto.UUID.dump!(ctx.import_id)

    rows =
      for {u, v, a} <- members,
          do: [env, list, imp, Ecto.UUID.dump!(u), Parse.id_hash(v), a, at]

    case Ket.Analytics.insert(table(ctx.st), rows,
           conn: ctx.st.conn,
           columns: @cols,
           types: @types
         ) do
      :ok -> :ok
      {:error, e} -> {:error, "members could not be written (#{inspect(e)})"}
    end
  end

  defp member_count(st, l, import_id) do
    sql = """
    SELECT count(*) FROM (SELECT DISTINCT user_id FROM #{table(st)}
      WHERE env_id = {env:UUID} AND list_id = {l:UUID} AND import_id = {i:UUID})
    """

    params = %{"env" => st.ctx.env_id, "l" => Audience.uuid!(l.id, "aul"), "i" => import_id}

    with {:ok, [[n]]} <- Audience.query(st, sql, params), do: {:ok, int(n)}
  end

  defp unmatched_file(_l, _import_id, []), do: {:ok, %{}}

  defp unmatched_file(l, import_id, rows) do
    env = Ket.Tenancy.get_environment(l.env_id)
    scope = %{org_id: org_of(env), project_id: env.project_id, env_id: env.id}
    key = Storage.key(scope, @kind, "#{l.id}/#{import_id}-unmatched", "csv")
    csv = [["line", "identifier", "reason"] | rows] |> Enum.map(&csv_line/1)

    case Storage.put(key, csv) do
      {:ok, _} ->
        {:ok,
         %{
           "unmatched_key" => key,
           "unmatched_expires_at" => iso(DateTime.add(now(), @keep_s, :second))
         }}

      {:error, e} ->
        {:error, "the unmatched file could not be stored (#{inspect(e)})"}
    end
  end

  defp org_of(env), do: Ket.Tenancy.get_project(env.project_id).org_id

  defp csv_line(cells), do: [Enum.map_join(cells, ",", &csv_cell/1), "\r\n"]

  # a cell starting with = + - @ is prefixed with ' so a spreadsheet never runs it as a formula
  defp csv_cell(v) do
    s = to_string(v)

    s =
      if String.starts_with?(s, ["=", "+", "-", "@"]) and not is_integer(v), do: "'" <> s, else: s

    if String.contains?(s, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(s, "\"", "\"\"") <> "\"",
      else: s
  end

  @doc """
  A download link for the latest import's unmatched rows (`line,identifier,reason` CSV, kept 7 days):
  `{:ok, %{url, expires_at, rows}}`. The caller checks `pii:read`.
  """
  @spec unmatched(map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def unmatched(target, id) do
    with {:ok, l} <- get(target.env_id, id) do
      case l.import do
        %{"unmatched_key" => key} = imp when is_binary(key) ->
          {:ok, url} = Storage.presign_get(key, @upload_ttl_s, filename: "#{l.id}-unmatched.csv")

          {:ok,
           %{
             url: url,
             expires_at: DateTime.add(now(), @upload_ttl_s, :second),
             rows: (imp["unmatched"] || 0) + (imp["invalid"] || 0)
           }}

        _ ->
          {:error,
           Error.new(:not_found, "the latest import has no unmatched rows (or they expired)")}
      end
    end
  end

  # --- members ------------------------------------------------------------------------------------------------------

  @doc """
  A page of the list's current members: `%{members: [%{user_id, id_hash, attrs}], next}` by user id. `opts`:
  `limit` (1..1000, default 100), `after` (a `usr_` id), plus the analytics options.
  """
  @spec members(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def members(env_id, id, opts \\ []) do
    limit = opts |> Keyword.get(:limit, 100) |> max(1) |> min(@batch)

    with {:ok, l} <- get(env_id, id),
         {:ok, st} <- Audience.st(env_id, opts),
         {:ok, after_uuid} <- after_uuid(opts[:after]) do
      if l.current_import,
        do: member_page(st, l, after_uuid, limit),
        else: {:ok, %{members: [], next: nil}}
    end
  end

  defp member_page(st, l, after_uuid, limit) do
    d = Ket.Analytics.dialect()

    sql = """
    SELECT #{d.str("user_id")}, id_hash, attrs FROM #{table(st)}
    WHERE env_id = {env:UUID} AND list_id = {l:UUID} AND import_id = {i:UUID} AND user_id > {after:UUID}
    ORDER BY user_id LIMIT #{limit}
    """

    params = %{
      "env" => st.ctx.env_id,
      "l" => Audience.uuid!(l.id, "aul"),
      "i" => l.current_import,
      "after" => after_uuid
    }

    with {:ok, rows} <- Audience.query(st, sql, params) do
      ms = for [u, h, a] <- rows, do: %{user_id: Audience.usr(u), id_hash: h, attrs: map(a)}
      {:ok, %{members: ms, next: if(length(ms) == limit, do: List.last(ms).user_id)}}
    end
  end

  defp after_uuid(nil), do: {:ok, "00000000-0000-0000-0000-000000000000"}

  defp after_uuid(id) do
    case Ket.ID.decode(id, "usr") do
      {:ok, bin} -> Ecto.UUID.load(bin)
      :error -> {:error, Error.new(:invalid_input, "after must be a usr_ id")}
    end
  end

  @doc """
  The `list.<column>` variables of `users` (`usr_` ids) from the lists an audience includes (`imports`:
  `%{aul_id => import uuid}`, the first list holding a user wins, in `order`): `%{usr_id => attrs}`.
  """
  @spec attrs(String.t(), [{String.t(), String.t()}], [String.t()], keyword()) :: map()
  def attrs(env_id, lists, users, opts \\ [])
  def attrs(_env_id, [], _users, _opts), do: %{}
  def attrs(_env_id, _lists, [], _opts), do: %{}

  def attrs(env_id, lists, users, opts) do
    case {Enum.reject(lists, fn {_, imp} -> is_nil(imp) end), Audience.st(env_id, opts)} do
      {[_ | _] = lists, {:ok, st}} -> list_attrs(st, lists, users)
      _ -> %{}
    end
  end

  defp list_attrs(st, lists, users) do
    d = Ket.Analytics.dialect()
    canon = st.ctx.canon_fn

    {conds, params} =
      lists
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{id, imp}, i}, p ->
        {"(list_id = {l#{i}:UUID} AND import_id = {i#{i}:UUID})",
         Map.merge(p, %{"l#{i}" => Audience.uuid!(id, "aul"), "i#{i}" => imp})}
      end)

    order =
      lists |> Enum.with_index() |> Map.new(fn {{id, _}, i} -> {Audience.uuid!(id, "aul"), i} end)

    sql = """
    SELECT #{d.str("#{canon}(user_id)")}, #{d.str("list_id")}, attrs FROM #{table(st)}
    WHERE env_id = {env:UUID} AND (#{Enum.join(conds, " OR ")})
      AND #{d.in_list("#{canon}(user_id)", "{us:Array(UUID)}")}
    """

    params =
      Map.merge(params, %{
        "env" => st.ctx.env_id,
        "us" => Enum.map(users, &Audience.uuid!(&1, "usr"))
      })

    case Audience.query(st, sql, params) do
      # the first list holding a user wins: later lists are put first, earlier ones overwrite them
      {:ok, rows} ->
        rows
        |> Enum.sort_by(fn [_, l, _] -> order[l] || 0 end, :desc)
        |> Map.new(fn [u, _, a] -> {Audience.usr(u), map(a)} end)

      _ ->
        %{}
    end
  end

  defp map(%{} = m), do: m
  defp map(pairs) when is_list(pairs), do: Map.new(pairs, fn {k, v} -> {k, v} end)

  defp map(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, m} when is_map(m) -> m
      _ -> %{}
    end
  end

  defp map(_), do: %{}

  # --- preview ------------------------------------------------------------------------------------------------------

  @doc """
  The mapping step (22 §4.2): parses the first #{@preview_rows} rows of `content` (or a URL list's URL) and says
  what was detected: `%{format, encoding, delimiter, header, columns, rows, suggested_id_column, suggested_id_kind}`.
  Nothing is stored.
  """
  @spec preview(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def preview(target, attrs) do
    with {:ok, bytes} <- preview_bytes(target, attrs),
         {:ok, p} <- parse_preview(bytes, attrs) do
      rows =
        p.rows
        |> Enum.take(@preview_rows)
        |> Enum.map(fn {_, cells} -> Enum.map(cells, &text/1) end)

      {col, kind} = suggest(p.columns, rows)

      {:ok,
       %{
         format: p.format,
         encoding: p.encoding,
         delimiter: p.delimiter,
         header: p.header,
         columns: p.columns,
         rows: rows,
         suggested_id_column: col,
         suggested_id_kind: kind
       }}
    end
  end

  defp preview_bytes(_target, %{content: c}) when is_binary(c) do
    if byte_size(c) > @max_bytes,
      do:
        {:error,
         Error.new(:invalid_input, "the file is larger than 200 MiB", %{field: "content"})},
      else: {:ok, c}
  end

  defp preview_bytes(target, %{id: id}) when is_binary(id) do
    with {:ok, l} <- get(target.env_id, id),
         :ok <- url_source(l) do
      case fetch(l.url) do
        {:ok, b} -> {:ok, b}
        {:error, m} -> {:error, Error.new(:unavailable, m)}
      end
    end
  end

  defp preview_bytes(_target, _),
    do:
      {:error,
       Error.new(:invalid_input, "pass content, or id of a URL list", %{field: "content"})}

  defp parse_preview(bytes, attrs) do
    opts = %{
      delimiter: attrs[:delimiter],
      encoding: attrs[:encoding],
      sheet: attrs[:sheet] || 1,
      header: attrs[:header],
      id_column: attrs[:id_column],
      id_kind: attrs[:id_kind]
    }

    case Parse.read(bytes, opts) do
      {:ok, p} -> {:ok, p}
      {:error, m} -> {:error, Error.new(:invalid_input, m, %{field: "content"})}
    end
  end

  # the first column whose sample values are mostly one identifier kind
  defp suggest(columns, rows) do
    found =
      for kind <- ~w(email phone user_id app_user_id),
          {c, i} <- Enum.with_index(columns),
          vals = for(r <- rows, v = Enum.at(r, i), is_binary(v) and v != "", do: v),
          vals != [],
          ok = Enum.count(vals, &match?({:ok, _}, Parse.normalize(kind, &1, nil))),
          kind not in ~w(app_user_id) or Regex.match?(~r/user|id/i, c),
          ok * 2 > length(vals),
          do: {c, kind}

    List.first(found) || {List.first(columns), "email"}
  end

  # --- maintenance --------------------------------------------------------------------------------------------------

  @doc """
  The 15-minute cron (`Ket.Messaging.Jobs.AudienceLists`): queues due URL refreshes, deletes retired imports older
  than 7 days and the members of deleted lists, and removes expired unmatched and failed-upload files.
  """
  @spec tick(DateTime.t()) :: :ok
  def tick(at \\ now()) do
    refresh_due(at)
    prune(at)
    :ok
  end

  defp refresh_due(at) do
    from(l in AudienceList,
      where:
        l.source == "url" and is_nil(l.deleted_at) and not is_nil(l.next_refresh_at) and
          l.next_refresh_at <= ^at,
      limit: 100
    )
    |> Repo.all()
    |> Enum.each(fn l ->
      if l.status == "importing" and l.import["status"] in ~w(queued running),
        do: :ok,
        else: queue(l, Ecto.UUID.generate(), %{"source" => "url"}, "queued")
    end)
  end

  @doc false
  @spec prune(DateTime.t(), keyword()) :: :ok
  def prune(at, opts \\ []) do
    cutoff = DateTime.add(at, -@keep_s, :second)

    from(l in AudienceList, where: not is_nil(l.deleted_at) or not is_nil(l.import))
    |> Repo.all()
    |> Enum.each(&prune_list(&1, at, cutoff, opts))
  end

  defp prune_list(%{deleted_at: %DateTime{}} = l, _at, _cutoff, opts) do
    if l.current_import || l.retired != [] do
      with {:ok, st} <- Audience.st(env_id(l), Keyword.put(opts, :pool, :write)),
           :ok <- delete_where(st, l, nil) do
        drop_files(l.import)

        Repo.update_all(from(x in AudienceList, where: x.id == ^l.id),
          set: [current_import: nil, retired: [], import: nil]
        )
      end
    end
  end

  defp prune_list(l, at, cutoff, opts) do
    {old, keep} = Enum.split_with(l.retired || [], &older?(&1["at"], cutoff))

    if old != [] do
      with {:ok, st} <- Audience.st(env_id(l), Keyword.put(opts, :pool, :write)),
           true <- Enum.all?(old, &(delete_where(st, l, &1["id"]) == :ok)) do
        Repo.update_all(from(x in AudienceList, where: x.id == ^l.id), set: [retired: keep])
      end
    end

    imp = l.import || %{}
    expired = for k <- ~w(unmatched file), older?(imp["#{k}_expires_at"], at), do: k

    if expired != [] do
      Enum.each(expired, &(imp["#{&1}_key"] && Storage.delete(imp["#{&1}_key"])))
      imp = Map.drop(imp, Enum.flat_map(expired, &["#{&1}_key", "#{&1}_expires_at"]))
      Repo.update_all(from(x in AudienceList, where: x.id == ^l.id), set: [import: imp])
    end
  end

  defp drop_files(nil), do: :ok

  defp drop_files(imp) do
    for k <- ~w(unmatched_key file_key), is_binary(imp[k]), do: Storage.delete(imp[k])
    :ok
  end

  defp older?(nil, _), do: false

  defp older?(iso, cutoff) do
    case DateTime.from_iso8601(iso) do
      {:ok, t, _} -> DateTime.compare(t, cutoff) != :gt
      _ -> false
    end
  end

  defp st_delete(l, import_id) do
    with {:ok, st} <- Audience.st(env_id(l), pool: :write), do: delete_where(st, l, import_id)
  end

  defp delete_where(st, l, import_id) do
    {where, params} =
      if import_id,
        do: {" AND import_id = {i:UUID}", %{"i" => import_id}},
        else: {"", %{}}

    params = Map.merge(params, %{"env" => st.ctx.env_id, "l" => Audience.uuid!(l.id, "aul")})

    case Ket.Analytics.delete(
           table(st),
           {"env_id = {env:UUID} AND list_id = {l:UUID}" <> where, params},
           conn: st.conn
         ) do
      :ok -> :ok
      {:error, e} -> {:error, "members could not be deleted (#{inspect(e)})"}
    end
  catch
    :exit, e -> {:error, "members could not be deleted (#{inspect(e)})"}
  end

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp table(st), do: "#{st.ctx.database}.#{@table}"

  defp env_id(l), do: l.env_id

  defp env_bin(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    bin
  end

  defp id_bin(id) do
    {:ok, bin} = Ket.ID.decode(id, "aul")
    bin
  end

  defp int(n) when is_integer(n), do: n
  defp int(n) when is_binary(n), do: String.to_integer(n)
  defp int(n) when is_float(n), do: trunc(n)

  defp now do
    %DateTime{microsecond: {us, _}} = at = DateTime.utc_now()
    %{at | microsecond: {us, 6}}
  end

  defp iso(at), do: DateTime.to_iso8601(at)
end

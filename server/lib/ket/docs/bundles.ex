defmodule Ket.Docs.Bundles do
  @moduledoc """
  Docs bundles (30 §14.3): the docs markdown of this server's release line downloaded from a docs site into the
  instance, so the agent's local tree can be newer than the image's without an upgrade.

  **Source.** A docs site build publishes `<base>/bundles/index.json` (`[{version, commit, built_at, sha256, bytes,
  files}]`) and `<base>/bundles/ket-docs-<x.y>.tar.gz`. Refresh reads `KET_DOCS_BUNDLE_URL` (the folder holding
  `index.json`), else `<KET_DOCS_UPSTREAM>/docs/bundles`, else `<KET_DOCS_PUBLIC_URL>/bundles`, and takes only the
  entry of this server's `x.y` (docs must match the code). The entry whose sha256 is already active is skipped (a build
  without git reports commit `unknown`, so the commit alone cannot tell bundles apart).

  **Checks.** The tarball is ≤ 64 MB with the entry's `bytes` and `sha256`; inflated ≤ 256 MB; every entry a
  regular file (directories allowed) named `*.md`, `*.txt` or `*.json`, relative, without `..`, ≤ 512 KB (as
  `Ket.Docs` caps), and none under `plan/` or `spikes/`. It is stored at `docs-bundles/<sha256>.tar.gz`.

  **Activate.** `activate/2` swaps this node's tree first (`Ket.Docs.Store.swap/1`), then marks the row active and
  broadcasts to the other nodes; `"bundled"` goes back to the image's tree. The 3 newest bundles are kept, older
  rows and their objects are removed after each refresh. `KET_DOCS_AUTO_REFRESH` (`off`, `daily`, `weekly`) runs
  the refresh from the daily cron `Ket.Docs.Jobs.Refresh`.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Docs.{Bundle, Remote, Store}
  alias Ket.Docs.Jobs.Refresh
  alias Ket.Error
  alias Ket.Repo

  @max_download 64 * 1024 * 1024
  @max_inflated 256 * 1024 * 1024
  @max_file 512 * 1024
  @keep 3
  # well past the 120 s tarball download and the checks
  @stuck_after 3600
  @exts ~w(.md .txt .json)

  # -- reading ------------------------------------------------------------------------------------------------------

  @doc "The active bundle row, or nil (the bundled tree)."
  @spec active_row() :: Bundle.t() | nil
  def active_row, do: Repo.one(from(b in Bundle, where: b.status == :active, limit: 1))

  @doc "When the newest bundle was fetched (nil: never)."
  @spec last_fetched_at() :: DateTime.t() | nil
  def last_fetched_at,
    do:
      Repo.one(
        from(b in Bundle,
          where: not is_nil(b.fetched_at),
          order_by: [desc: b.fetched_at],
          limit: 1,
          select: b.fetched_at
        )
      )

  @doc "One bundle by id."
  @spec get(String.t()) :: {:ok, Bundle.t()} | {:error, Error.t()}
  def get(id) do
    case Ket.ID.decode(id) do
      {:ok, {"dcb", _}} ->
        case Repo.get(Bundle, id) do
          nil -> {:error, Error.new(:not_found, "no such docs bundle")}
          b -> {:ok, b}
        end

      _ ->
        {:error, Error.new(:invalid_id, "not a docs bundle id (dcb_...)")}
    end
  end

  @doc "A page of bundles, newest first (`Ket.Repo.Page`)."
  @spec list(pos_integer() | nil, String.t() | nil) ::
          {:ok, {[Bundle.t()], String.t() | nil}} | {:error, Error.t()}
  def list(limit, cursor),
    do: Repo.Page.query(Bundle, [desc: :inserted_at, desc: :id], limit, cursor)

  @doc "This server's release line `x.y` (the bundle versions refresh accepts)."
  @spec line() :: String.t()
  def line do
    vsn = to_string(Application.spec(:ket, :vsn) || "0.0.0")

    case String.split(vsn, ".") do
      [x, y | _] -> "#{x}.#{y}"
      _ -> vsn
    end
  end

  @doc """
  Where refresh reads `index.json`: `override`, else `KET_DOCS_BUNDLE_URL`, else `<KET_DOCS_UPSTREAM>/docs/bundles`,
  else `<KET_DOCS_PUBLIC_URL>/bundles`; nil when none is set. A trailing `/index.json` is dropped.
  """
  @spec source_url(String.t() | nil) :: String.t() | nil
  def source_url(override \\ nil) do
    boot = Application.get_env(:ket, :boot, [])

    cond do
      present?(override) -> base(override)
      present?(boot[:docs_bundle_url]) -> base(boot[:docs_bundle_url])
      present?(boot[:docs_upstream]) -> base(boot[:docs_upstream]) <> "/docs/bundles"
      present?(boot[:docs_public_url]) -> base(boot[:docs_public_url]) <> "/bundles"
      true -> nil
    end
  end

  defp present?(v), do: is_binary(v) and String.trim(v) != ""

  defp base(url),
    do:
      url
      |> String.trim()
      |> String.replace_suffix("/index.json", "")
      |> String.trim_trailing("/")

  # -- refresh ------------------------------------------------------------------------------------------------------

  @doc """
  Starts a refresh (`docs.refresh`): reads the index now, then either answers `{:ok, %{bundle, skipped: true}}`
  (the entry's sha256 is already active) or inserts a `downloading` row and queues the download
  (`Ket.Docs.Jobs.Refresh`), answering `{:ok, %{bundle, skipped: false}}`. `opts`: `source_url`, `activate`
  (default true), `by` (the actor ref recorded on activation).
  """
  @spec refresh(map()) :: {:ok, %{bundle: Bundle.t(), skipped: boolean()}} | {:error, Error.t()}
  def refresh(opts) do
    with {:ok, source} <- source(opts[:source_url]),
         {:ok, entry} <- index_entry(source) do
      case active_row() do
        %Bundle{sha256: sha} = b when sha == entry.sha256 ->
          {:ok, %{bundle: b, skipped: true}}

        _ ->
          b = insert_downloading(source, entry)

          {:ok, _} =
            Oban.insert(
              Refresh.new(%{
                "bundle_id" => b.id,
                "activate" => opts[:activate] != false,
                "by" => opts[:by]
              })
            )

          {:ok, %{bundle: b, skipped: false}}
      end
    end
  end

  @doc """
  The cron's refresh (`KET_DOCS_AUTO_REFRESH`): nothing when `off`, or when `weekly` and the newest bundle was
  fetched less than 6.5 days ago; else a refresh run in this process. Returns `:ok`, `:skipped` or an error.
  """
  @spec auto_refresh(DateTime.t()) :: :ok | :skipped | {:error, Error.t()}
  def auto_refresh(now \\ DateTime.utc_now()) do
    mode = Keyword.get(Application.get_env(:ket, :boot, []), :docs_auto_refresh, :off)
    last = last_fetched_at()

    cond do
      mode not in [:daily, :weekly] ->
        :skipped

      mode == :weekly and last != nil and DateTime.diff(now, last) < 6 * 86_400 + 43_200 ->
        :skipped

      true ->
        auto_fetch()
    end
  end

  defp auto_fetch do
    with {:ok, source} <- source(nil),
         {:ok, entry} <- index_entry(source) do
      if match?(%Bundle{sha256: s} when s == entry.sha256, active_row()),
        do: :skipped,
        else: finish(insert_downloading(source, entry), true, "system:auto_refresh")
    end
  end

  @doc "When the cron next refreshes for `mode` after the last fetch (nil when `off`)."
  @spec next_run(atom(), DateTime.t() | nil, DateTime.t()) :: DateTime.t() | nil
  def next_run(mode, last, now \\ DateTime.utc_now())
  def next_run(mode, _last, _now) when mode not in [:daily, :weekly], do: nil

  def next_run(mode, last, now) do
    tick = next_tick(now)

    if mode == :weekly and last != nil do
      due = DateTime.add(last, 6 * 86_400 + 43_200)
      if DateTime.compare(due, tick) == :gt, do: next_tick(due), else: tick
    else
      tick
    end
  end

  # the cron runs at 04:29 UTC (Ket.Docs.Jobs.Refresh.cron/0)
  defp next_tick(after_at) do
    today = %{DateTime.truncate(after_at, :second) | hour: 4, minute: 29, second: 0}
    if DateTime.compare(today, after_at) == :gt, do: today, else: DateTime.add(today, 86_400)
  end

  defp source(override) do
    case source_url(override) do
      nil ->
        {:error,
         Error.new(
           :invalid_input,
           "no bundle source: set KET_DOCS_BUNDLE_URL, KET_DOCS_UPSTREAM or KET_DOCS_PUBLIC_URL"
         )}

      url ->
        {:ok, url}
    end
  end

  defp insert_downloading(source, entry) do
    Repo.insert!(%Bundle{
      version: entry.version,
      commit: entry.commit,
      built_at: entry.built_at,
      sha256: entry.sha256,
      bytes: entry.bytes,
      file_count: entry.files,
      source_url: source,
      status: :downloading
    })
  end

  @doc "The `index.json` entry of this release line at `source`, validated."
  @spec index_entry(String.t()) :: {:ok, map()} | {:error, Error.t()}
  def index_entry(source) do
    with {:ok, body} <- download(source <> "/index.json", 1024 * 1024, 10_000),
         {:ok, list} when is_list(list) <- json(body) do
      line = line()

      case Enum.find(list, &(is_map(&1) and &1["version"] == line)) do
        nil -> {:error, upstream("the bundle index lists no bundle for #{line}")}
        e -> parse_entry(e)
      end
    else
      {:ok, _} -> {:error, upstream("the bundle index is not a list")}
      {:error, %Error{}} = e -> e
    end
  end

  defp json(body) do
    case Jason.decode(body) do
      {:ok, v} -> {:ok, v}
      {:error, _} -> {:error, upstream("the bundle index is not JSON")}
    end
  end

  defp parse_entry(e) do
    with true <- is_binary(e["commit"]) and e["commit"] =~ ~r/\A[0-9A-Za-z._-]{1,64}\z/,
         true <- is_binary(e["sha256"]) and e["sha256"] =~ ~r/\A[0-9a-f]{64}\z/,
         true <- is_integer(e["bytes"]) and e["bytes"] > 0,
         true <- e["files"] == nil or (is_integer(e["files"]) and e["files"] >= 0) do
      {:ok,
       %{
         version: e["version"],
         commit: e["commit"],
         sha256: e["sha256"],
         bytes: e["bytes"],
         files: e["files"] || 0,
         built_at: built_at(e["built_at"])
       }}
    else
      _ -> {:error, upstream("the bundle index entry is malformed")}
    end
  end

  defp built_at(v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, at, _} -> %{at | microsecond: {elem(at.microsecond, 0), 6}}
      _ -> nil
    end
  end

  defp built_at(_v), do: nil

  @doc """
  Runs the download of row `id` (the job): fetch, check, store, mark `ready`, activate when `activate`, prune.
  A failure marks the row `failed` with the reason. Returns the row's final state.
  """
  @spec run(String.t(), boolean(), String.t() | nil) :: {:ok, Bundle.t()} | {:error, Error.t()}
  def run(id, activate, by) do
    case Repo.get(Bundle, id) do
      %Bundle{status: :downloading} = b -> finish(b, activate, by)
      %Bundle{} = b -> {:ok, b}
      nil -> {:error, Error.new(:not_found, "no such docs bundle")}
    end
  end

  defp finish(b, activate, by) do
    with {:ok, gz} <- download(tarball(b), @max_download),
         :ok <- verify(gz, b),
         {:ok, %{files: files}} <- check_tar(gz),
         {:ok, _} <- store(b, gz) do
      b = update!(b, status: :ready, file_count: files, fetched_at: now(), error: nil)
      prune()
      if activate, do: activate(b.id, by), else: {:ok, b}
    else
      {:error, %Error{} = e} ->
        update!(b, status: :failed, error: e.message, fetched_at: now())
        {:error, e}
    end
  end

  defp tarball(b), do: "#{b.source_url}/ket-docs-#{b.version}.tar.gz"

  defp verify(gz, b) do
    cond do
      byte_size(gz) != b.bytes ->
        {:error, upstream("the bundle has #{byte_size(gz)} bytes, the index says #{b.bytes}")}

      sha256(gz) != b.sha256 ->
        {:error, upstream("the bundle's sha256 does not match the index")}

      true ->
        :ok
    end
  end

  defp store(b, gz) do
    case Ket.Storage.put(Bundle.object_key(b.sha256), gz) do
      {:ok, n} ->
        {:ok, n}

      {:error, reason} ->
        {:error, Error.new(:unavailable, "storing the bundle failed: #{inspect(reason)}")}
    end
  end

  # the index is small: a stalled source must not hold the docs.refresh call for the tarball's 120 s
  defp download(url, max, timeout \\ 120_000) do
    opts =
      Keyword.merge(Remote.egress(),
        timeout: timeout,
        max_body: max,
        overflow: :error
      )

    case Ket.Egress.request("GET", url, [{"user-agent", "ket-docs-client"}], "", opts) do
      {:ok, %{status: 200, body: body}} ->
        {:ok, body}

      {:ok, %{status: s}} ->
        {:error, upstream("#{redact(url)} answered HTTP #{s}")}

      {:error, :too_large} ->
        {:error, upstream("#{redact(url)} is over #{div(max, 1_048_576)} MB")}

      {:error, :timeout} ->
        {:error, upstream("#{redact(url)} timed out")}

      {:error, {:blocked, why}} ->
        {:error, upstream("#{redact(url)} is blocked (#{why})")}

      {:error, _} ->
        {:error, upstream("#{redact(url)} is unreachable")}
    end
  end

  @doc "A configured URL without credentials or query (for answers to non-admins); nil and non-URLs as given."
  @spec redact_url(String.t() | nil) :: String.t() | nil
  def redact_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: h} = u when is_binary(h) -> URI.to_string(%{u | userinfo: nil, query: nil})
      _ -> url
    end
  end

  def redact_url(other), do: other

  # a URL in an error never carries credentials or a query
  defp redact(url) do
    case URI.parse(url) do
      %URI{host: h} = u when is_binary(h) -> URI.to_string(%{u | userinfo: nil, query: nil})
      _ -> "the bundle source"
    end
  end

  @doc "Lowercase hex SHA-256."
  @spec sha256(binary()) :: String.t()
  def sha256(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)

  @doc """
  Checks a bundle tarball (gzip) entry by entry: `{:ok, %{files: n, tar: inflated}}` or `{:error, %Ket.Error{}}`
  naming the first bad entry. The inflated tar is what `Ket.Docs.Store` extracts.
  """
  @spec check_tar(binary()) :: {:ok, %{files: pos_integer(), tar: binary()}} | {:error, Error.t()}
  def check_tar(gz) do
    with {:ok, tar} <- gunzip(gz),
         {:ok, entries} <- table(tar),
         :ok <- Enum.reduce_while(entries, :ok, &entry/2) do
      case Enum.count(entries, &(elem(&1, 1) == :regular)) do
        0 -> {:error, invalid("the bundle holds no file")}
        n -> {:ok, %{files: n, tar: tar}}
      end
    end
  end

  defp table(tar) do
    case :erl_tar.table({:binary, tar}, [:verbose]) do
      {:ok, entries} -> {:ok, entries}
      {:error, _} -> {:error, invalid("the bundle is not a tar file")}
    end
  end

  defp entry({name, type, size, _mtime, _mode, _uid, _gid}, :ok) do
    name = to_string(name)
    segs = String.split(name, "/", trim: true)

    problem = path_problem(name, segs) || file_problem(name, type, size)

    if problem,
      do:
        {:halt,
         {:error, invalid("bundle entry #{inspect(String.slice(name, 0, 200))} #{problem}")}},
      else: {:cont, :ok}
  end

  defp path_problem(name, segs) do
    cond do
      String.starts_with?(name, "/") or name =~ ~r/\A[A-Za-z]:/ -> "is an absolute path"
      ".." in segs or String.contains?(name, "\\") -> "leaves the bundle"
      segs == [] -> "has no name"
      hd(segs) in ["plan", "spikes"] -> "is not docs"
      true -> nil
    end
  end

  defp file_problem(_name, :directory, _size), do: nil
  defp file_problem(_name, type, _size) when type != :regular, do: "is not a regular file"

  defp file_problem(name, :regular, size) do
    cond do
      Path.extname(name) not in @exts -> "is not .md, .txt or .json"
      size > @max_file -> "is over 512 KB"
      true -> nil
    end
  end

  # inflates with a cap, so a small tarball cannot expand without bound
  defp gunzip(gz) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      inflate(z, :zlib.safeInflate(z, gz), [], 0)
    rescue
      _ -> {:error, invalid("the bundle is not a gzip file")}
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {:continue, out}, acc, n) do
    n = n + IO.iodata_length(out)

    if n > @max_inflated,
      do: {:error, invalid("the bundle inflates past 256 MB")},
      else: inflate(z, :zlib.safeInflate(z, []), [acc, out], n)
  end

  defp inflate(_z, {:finished, out}, acc, n) do
    if n + IO.iodata_length(out) > @max_inflated,
      do: {:error, invalid("the bundle inflates past 256 MB")},
      else: {:ok, IO.iodata_to_binary([acc, out])}
  end

  defp inflate(_z, _other, _acc, _n), do: {:error, invalid("the bundle is not a gzip file")}

  # -- activate and delete --------------------------------------------------------------------------------------------

  @doc """
  Makes `target` (a `dcb_` id of a `ready` or `active` bundle, or `"bundled"`) the local tree of every node. This node
  swaps first; when it cannot (a missing or corrupt object), nothing changes and the error is returned. Returns
  `{:ok, %{active: bundle | nil, previous: id | "bundled"}}`.
  """
  @spec activate(String.t(), String.t() | nil) ::
          {:ok, %{active: Bundle.t() | nil, previous: String.t()}} | {:error, Error.t()}
  def activate(target, by) do
    previous =
      case active_row() do
        nil -> "bundled"
        b -> b.id
      end

    with {:ok, b} <- target_row(target),
         {:ok, _} <- swap(b) do
      {:ok, row} = Repo.transaction(fn -> mark_active(b, by) end)
      Store.broadcast(row)
      {:ok, %{active: row, previous: previous}}
    end
  end

  defp mark_active(b, by) do
    Repo.update_all(from(x in Bundle, where: x.status == :active), set: [status: :ready])
    if b, do: update!(b, status: :active, activated_at: now(), activated_by: by, error: nil)
  end

  defp target_row("bundled"), do: {:ok, nil}

  defp target_row(id) do
    with {:ok, b} <- get(id) do
      if b.status in [:ready, :active],
        do: {:ok, b},
        else:
          {:error,
           Error.new(:conflict, "the bundle is #{b.status}: only a ready bundle activates")}
    end
  end

  defp swap(b) do
    case Store.swap(Store.info(b)) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        if b && reason == "the bundle object is missing",
          do: update!(b, status: :missing, error: reason)

        {:error, Error.new(:unavailable, "this node cannot read the bundle: #{reason}")}
    end
  end

  @doc "Deletes a bundle that is not active, and its object when no other row shares it."
  @spec delete(String.t()) :: {:ok, Bundle.t()} | {:error, Error.t()}
  def delete(id) do
    with {:ok, b} <- get(id) do
      if b.status == :active do
        {:error, Error.new(:conflict, "the bundle is active: activate another tree first")}
      else
        Repo.delete!(b)
        drop_object(b.sha256)
        {:ok, b}
      end
    end
  end

  # keeps the 3 newest usable bundles, and the active one wherever it is; failed rows go, and a row stuck
  # `downloading` past the job's lifetime (its node died) is marked failed first
  defp prune do
    stale = DateTime.add(now(), -@stuck_after, :second)

    from(b in Bundle, where: b.status == :downloading and b.inserted_at < ^stale)
    |> Repo.update_all(
      set: [status: :failed, error: "the download did not finish", fetched_at: now()]
    )

    rows =
      from(b in Bundle,
        where: b.status != :downloading,
        order_by: [desc: b.inserted_at, desc: b.id]
      )
      |> Repo.all()

    {failed, usable} = Enum.split_with(rows, &(&1.status == :failed))
    old = failed ++ (usable |> Enum.drop(@keep) |> Enum.reject(&(&1.status == :active)))

    for b <- old do
      Repo.delete!(b)
      drop_object(b.sha256)
    end

    :ok
  end

  defp drop_object(sha) do
    unless Repo.exists?(from(b in Bundle, where: b.sha256 == ^sha)),
      do: Ket.Storage.delete(Bundle.object_key(sha))

    :ok
  end

  defp update!(b, fields), do: b |> Ecto.Changeset.change(fields) |> Repo.update!()

  defp now, do: DateTime.utc_now()
  defp upstream(message), do: Error.new(:upstream_error, message)
  defp invalid(message), do: Error.new(:invalid_input, message)
end

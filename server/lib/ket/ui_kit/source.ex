defmodule Ket.UiKit.Source do
  @moduledoc """
  UI Kit items in the project repo (19 §4.1–§4.2): `ui/<kind>/<name>/` directories and `templates/<key>/email.tsx`
  React emails, read from git commits.

  - `scan/2`: the items of a commit (`%{path => %{kind, name, sha, type}}`) and the misplaced entries under `ui/`.
  - `ensure/4`: the `Ket.UiKit.Version` of an item at a commit, validated by `Ket.UiKit.Manifest` and inserted on
    first sight; keyed by the item's tree id plus the trees of the components and kit it imports (transitively),
    so identical trees across branches and envs share one version.
  - `check_tree/3`: a `Ket.Scripts.GitDeploy` tree check run on every pushed branch (env branches and free ones):
    the first error of the first broken item refuses the ref update (`ui invalid: <file>:<line>: <message>`). Items
    are checked by `Ket.UiKit.Manifest` then compiled by `Ket.UiKit.Compile` (#374); on an env branch an item over
    its size budget refuses the push too (`ui_over_budget`, 19 §6.6).
  - `prebuild/2`: a GitDeploy prebuild, outside the push transaction: compiles the pushed commits' new items so the
    check above hits the compile cache.
  - `deploy_gate/4`: a GitDeploy deploy gate: on an env whose `require_approval` lists `ui:deploy` or
    `scripts:deploy`, or for a pusher without `ui:deploy`, a push that changes UI items becomes a deploy request.
  - `deployed/2`: a GitDeploy deploy hook: when `refs/ket/deployed/<env>` moves, the env's `ui_env_versions` become
    the items of that commit.
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.{Authz, Git, Repo}
  alias Ket.Git.{Object, Store}
  alias Ket.UiKit.{Compile, Delivery, EnvVersion, Item, Manifest, Vendor, Version}

  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @web_kinds Manifest.kinds() -- ["email"]
  # reading stops past these (the manifest check reports the item limits)
  @max_read_files 201
  @max_read_bytes 8 * 1024 * 1024
  @max_depth 8

  @type item :: %{kind: String.t(), name: String.t(), sha: binary(), type: :tree | :blob}

  @doc "The root tree of `commit`."
  @spec root(String.t(), binary()) :: {:ok, binary()} | :error
  def root(pid, commit) do
    with {:ok, :commit, body} <- Store.body(pid, commit),
         {:ok, c} <- Object.parse_commit(body) do
      {:ok, c.tree}
    else
      _ -> :error
    end
  end

  @doc """
  The items of `commit`: `{items, problems}`, `problems` being `[{path, message}]` for unknown kind directories
  and badly named items under `ui/`.
  """
  @spec scan(String.t(), binary() | nil) :: {%{String.t() => item()}, [{String.t(), String.t()}]}
  def scan(_pid, nil), do: {%{}, []}

  def scan(pid, commit) do
    case root(pid, commit) do
      {:ok, root} ->
        top = entries(pid, root)
        {ui, problems} = ui_items(pid, tree_of(top, "ui"))
        {Map.merge(ui, emails(pid, tree_of(top, "templates"))), problems}

      :error ->
        {%{}, []}
    end
  end

  defp ui_items(_pid, nil), do: {%{}, []}

  defp ui_items(pid, ui) do
    Enum.reduce(entries(pid, ui), {%{}, []}, fn
      {"40000", kind, ksha}, acc when kind in @web_kinds ->
        Enum.reduce(entries(pid, ksha), acc, &ui_item(kind, &1, &2))

      {"40000", kind, _}, {items, problems} ->
        {items,
         [{"ui/#{kind}", "unknown kind #{kind} (#{Enum.join(@web_kinds, ", ")})"} | problems]}

      _file, acc ->
        acc
    end)
  end

  defp ui_item(kind, {"40000", name, sha}, {items, problems}) do
    path = "ui/#{kind}/#{name}"

    if Regex.match?(@slug, name),
      do: {Map.put(items, path, %{kind: kind, name: name, sha: sha, type: :tree}), problems},
      else:
        {items,
         [{path, "an item is named like a slug (lowercase letters, digits, - and _)"} | problems]}
  end

  defp ui_item(_kind, _file, acc), do: acc

  defp emails(_pid, nil), do: %{}

  defp emails(pid, templates) do
    for {"40000", key, ksha} <- entries(pid, templates),
        {mode, "email.tsx", sha} <- entries(pid, ksha),
        mode != "40000",
        into: %{},
        do: {"templates/#{key}/email.tsx", %{kind: "email", name: key, sha: sha, type: :blob}}
  end

  defp tree_of(entries, name) do
    Enum.find_value(entries, fn
      {"40000", ^name, sha} -> sha
      _ -> nil
    end)
  end

  defp entries(pid, tree) do
    with {:ok, :tree, body} <- Store.body(pid, tree),
         {:ok, es} <- Object.parse_tree(body) do
      es
    else
      _ -> []
    end
  end

  @doc "The files of `item`: `%{relative path => {blob sha hex, bytes}}` (emails: `email.tsx`)."
  @spec files(String.t(), item()) :: %{String.t() => {String.t(), binary()}}
  def files(pid, %{type: :blob, sha: sha}) do
    case Store.body(pid, sha) do
      {:ok, :blob, body} -> %{"email.tsx" => {Object.hex(sha), body}}
      _ -> %{}
    end
  end

  def files(pid, %{type: :tree, sha: sha}) do
    blobs = walk(pid, sha, "", 0, [])
    bodies = Store.bodies(pid, Enum.map(blobs, &elem(&1, 1)))

    {files, _} =
      Enum.reduce(blobs, {%{}, 0}, fn {path, sha}, {acc, total} ->
        case bodies[sha] do
          {:blob, body} when total + byte_size(body) <= @max_read_bytes ->
            {Map.put(acc, path, {Object.hex(sha), body}), total + byte_size(body)}

          _ ->
            {acc, total}
        end
      end)

    files
  end

  # [{relative path, blob sha}], at most @max_read_files
  defp walk(_pid, _tree, _prefix, depth, acc) when depth > @max_depth, do: acc

  defp walk(pid, tree, prefix, depth, acc) do
    Enum.reduce(entries(pid, tree), acc, fn
      _, acc when length(acc) >= @max_read_files -> acc
      {"40000", name, sha}, acc -> walk(pid, sha, prefix <> name <> "/", depth + 1, acc)
      {"160000", _, _}, acc -> acc
      {_mode, name, sha}, acc -> [{prefix <> name, sha} | acc]
    end)
  end

  # --- versions ----------------------------------------------------------------------------------------------

  @doc """
  The version of item `path` (in `items`, the scan of `commit`): found by its key or validated and inserted.
  `{:ok, item_row, version}` or `{:error, diagnostics}`. Runs in the caller's transaction.
  """
  @spec ensure(String.t(), binary(), String.t(), map()) ::
          {:ok, Item.t(), Version.t()} | {:error, [map()]}
  def ensure(pid, commit, path, items) do
    it = Map.fetch!(items, path)
    key = key(pid, it, items)
    row = item_row(pid, path, it.kind)

    case Repo.get_by(Version, item_id: row.id, tree_sha: key) do
      %Version{} = v -> {:ok, row, v}
      nil -> validate(pid, commit, row, it, items, key)
    end
  end

  defp validate(pid, commit, row, it, items, key) do
    files = files(pid, it)

    case build(pid, row.path, it, items, files) do
      {:ok, out, warnings} ->
        listing =
          files
          |> Enum.sort()
          |> Enum.map(fn {p, {sha, b}} ->
            %{"path" => p, "sha" => sha, "bytes" => byte_size(b)}
          end)

        row = retitle(row, out["manifest"]["title"])

        attrs = %{
          id: Ket.ID.generate("uiv"),
          item_id: row.id,
          tree_sha: key,
          commit_sha: Object.hex(commit),
          status: "ready",
          runtime: Manifest.runtime(it.kind, out["manifest"]),
          output: Map.put(out, "files", listing),
          diagnostics: warnings,
          inserted_at: DateTime.utc_now()
        }

        Repo.insert(struct(Version, attrs),
          on_conflict: :nothing,
          conflict_target: [:item_id, :tree_sha]
        )

        {:ok, row, Repo.get_by!(Version, item_id: row.id, tree_sha: key)}

      {:error, diags} ->
        {:error, diags}
    end
  end

  # the manifest check, then the compile (19 §6): `{:ok, output, warnings}` (output["build"] holds the compiled
  # files) or `{:error, diagnostics}`
  defp build(pid, path, it, items, files) do
    bins = Map.new(files, fn {p, {_, b}} -> {p, b} end)

    ctx = %{
      components: names(items, "component"),
      kits: kits(items),
      packages: Vendor.extra_names()
    }

    with {:ok, out, warnings} <- Manifest.check(it.kind, path, bins, ctx),
         {:ok, build, cwarn} <- compile(pid, path, it, items, bins, out),
         {:ok, variants, vwarn} <-
           if(build,
             do: variant_builds(pid, path, it, items, bins, out, ctx),
             else: {:ok, %{}, []}
           ) do
      {:ok, with_build(out, build, delivery_strings(pid, bins, out, build), variants),
       warnings ++ cwarn ++ vwarn}
    end
  end

  defp with_build(out, nil, _strings, _variants), do: out

  defp with_build(out, build, strings, variants) do
    build =
      build
      |> Map.put("strings", strings)
      |> then(&if variants == %{}, do: &1, else: Map.put(&1, "variants", variants))

    Map.merge(out, %{"compiled" => true, "build" => build})
  end

  # nothing to store for an item that does not compile
  defp delivery_strings(_pid, _bins, _out, nil), do: nil
  defp delivery_strings(pid, bins, out, _build), do: delivery_strings(pid, bins, out)

  # 19 §11.2: a `variants/<key>/` overlay replaces base files; each overlay is checked and compiled like the base
  # (props-only variants of `ui.json` need no build)
  defp variant_builds(pid, path, it, items, bins, out, ctx) do
    base = Map.reject(bins, fn {p, _} -> String.starts_with?(p, "variants/") end)

    Enum.reduce_while(out["variants"] || [], {:ok, %{}, []}, fn key, {:ok, acc, ws} ->
      case variant_build({pid, path, it, items}, base, bins, ctx, key) do
        :none -> {:cont, {:ok, acc, ws}}
        {:ok, vb, w} -> {:cont, {:ok, Map.put(acc, key, vb), ws ++ w}}
        {:error, diags} -> {:halt, {:error, diags}}
      end
    end)
  end

  defp variant_build({pid, path, it, items}, base, bins, ctx, key) do
    prefix = "variants/#{key}/"

    overlay =
      for {p, b} <- bins, String.starts_with?(p, prefix), into: %{} do
        {String.replace_prefix(p, prefix, ""), b}
      end

    files = Map.merge(base, overlay)

    with false <- overlay == %{},
         {:ok, vout, w1} <- Manifest.check(it.kind, path, files, ctx),
         {:ok, vb, w2} <- compile(pid, path, it, items, files, vout) do
      vb = vb && Map.put(vb, "strings", delivery_strings(pid, files, vout))
      {:ok, vb, variant_diags(w1 ++ w2, key)}
    else
      true -> :none
      {:error, diags} -> {:error, variant_diags(diags, key)}
    end
  end

  defp variant_diags(diags, key),
    do: Enum.map(diags, &Map.update(&1, "message", "", fn m -> "variant #{key}: " <> m end))

  @doc """
  The strings files an SDK loads (19 §11.3): per locale, the default locale's strings under the locale's own,
  stored content-addressed like the compiled files: `%{locale => %{"file" => <sha256>.json, "sri" => sha384}}`.
  """
  def delivery_strings(pid, bins, out) do
    default = get_in(out, ["manifest", "locales", "default"]) || "en"
    read = fn l -> decode_strings(bins["strings/#{l}.json"]) end
    base = read.(default)

    for l <- out["locales"] || [], into: %{} do
      bin = Jason.encode!(Map.merge(base, read.(l)))
      file = Base.encode16(:crypto.hash(:sha256, bin), case: :lower) <> ".json"
      _ = Ket.Storage.put("ui/#{pid}/#{file}", bin)
      {l, %{"file" => file, "sri" => "sha384-" <> Base.encode64(:crypto.hash(:sha384, bin))}}
    end
  end

  defp decode_strings(nil), do: %{}

  defp decode_strings(bin) do
    case Jason.decode(bin) do
      {:ok, %{} = m} -> Map.filter(m, fn {k, v} -> is_binary(k) and is_binary(v) end)
      _ -> %{}
    end
  end

  defp compile(pid, path, it, items, bins, out) do
    if compile?() do
      Compile.run(%{
        project_id: pid,
        kind: it.kind,
        path: path,
        files: bins,
        manifest: out,
        components: component_files(pid, it, items),
        typecheck: typecheck(pid),
        store: true
      })
    else
      {:ok, nil, []}
    end
  end

  @doc "Whether pushes compile UI items (`config :ket, Ket.UiKit, compile: false` turns it off, e.g. in tests)."
  def compile?, do: Keyword.get(Application.get_env(:ket, Ket.UiKit, []), :compile, true)

  @doc """
  The type-check mode of project `pid`'s compiles: `:required` unless its setting `ui.require_typecheck` is false
  (then `:advisory`); `config :ket, Ket.UiKit, typecheck:` overrides it.
  """
  def typecheck(pid) do
    case Keyword.get(Application.get_env(:ket, Ket.UiKit, []), :typecheck) do
      nil -> project_typecheck(Ket.Tenancy.get_project(pid))
      mode -> mode
    end
  end

  defp project_typecheck(%{settings: %{} = st}) do
    off? = get_in(st, ["ui", "require_typecheck"]) == false
    if off? or st["ui.require_typecheck"] == false, do: :advisory, else: :required
  end

  defp project_typecheck(_), do: :required

  @doc "The files of the components `it` imports (transitively): `%{name => %{relative path => bytes}}`."
  def component_files(pid, it, items), do: components(pid, deps(it, pid, items), items)

  @doc """
  The files of the components that `files` (an item's files, e.g. unsaved ones: `%{path => bytes}`) import,
  transitively through the components in `items`.
  """
  def component_files_of(pid, files, items) do
    refs = files |> Enum.flat_map(fn {p, b} -> file_refs({p, {nil, b}}) end) |> Enum.uniq()
    components(pid, closure(pid, items, refs, MapSet.new()), items)
  end

  defp components(pid, paths, items) do
    for "ui/component/" <> name = p <- paths,
        c = items[p],
        c != nil,
        into: %{},
        do: {name, Map.new(files(pid, c), fn {f, {_, b}} -> {f, b} end)}
  end

  @doc """
  GitDeploy prebuild (outside any transaction, before the ref update): compiles the UI items of the pushed commits
  that have no version yet, so the push check's compile is a cache hit. Returns progress lines.
  """
  @spec prebuild(String.t(), [binary()]) :: [String.t()]
  def prebuild(pid, shas) do
    if compile?() do
      shas
      |> Enum.uniq()
      |> Enum.flat_map(&keyed_items(pid, &1))
      |> Enum.uniq_by(fn {path, key, _, _} -> {path, key} end)
      |> Enum.reject(fn {path, key, _, _} -> known?(pid, path, key) end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {path, _, it, items} -> prebuild_line(pid, path, it, items) end)
    else
      []
    end
  end

  defp keyed_items(pid, sha) do
    {items, _} = scan(pid, sha)
    for {path, it} <- items, do: {path, key(pid, it, items), it, items}
  end

  defp prebuild_line(pid, path, it, items) do
    case build(pid, path, it, items, files(pid, it)) do
      {:ok, _, _} -> "compiling #{path} ... ok"
      {:error, [d | _]} -> "compiling #{path} ... failed: #{first(d)}"
      {:error, []} -> "compiling #{path} ... failed"
    end
  end

  defp known?(pid, path, key),
    do:
      Repo.exists?(
        from(v in Version,
          join: i in Item,
          on: i.id == v.item_id,
          where: i.project_id == ^pid and i.path == ^path and v.tree_sha == ^key
        )
      )

  defp names(items, kind),
    do: for({_, %{kind: ^kind, name: n}} <- items, into: MapSet.new(), do: n)

  defp kits(items), do: for({p, %{kind: "survey_kit"}} <- items, into: MapSet.new(), do: p)

  defp item_row(pid, path, kind) do
    case Repo.get_by(Item, project_id: pid, path: path) do
      %Item{} = i ->
        i

      nil ->
        now = DateTime.utc_now()

        Repo.insert(
          %Item{project_id: pid, path: path, kind: kind, inserted_at: now, updated_at: now},
          on_conflict: :nothing,
          conflict_target: [:project_id, :path]
        )

        Repo.get_by!(Item, project_id: pid, path: path)
    end
  end

  defp retitle(%Item{title: t} = row, t), do: row
  defp retitle(row, nil), do: row

  defp retitle(row, title),
    do: row |> Ecto.Changeset.change(title: title) |> Repo.update!()

  @doc """
  The version key of `it` in `items`: its tree id, or a sha1 over it and the ids of the components and kit it
  imports (transitively) when it has any.
  """
  @spec key(String.t(), item(), map()) :: String.t()
  # a content id next to git's own sha1 tree ids, not a security hash
  # sobelow_skip ["Crypto.WeakHash"]
  def key(pid, it, items) do
    case it |> deps(pid, items) |> Enum.sort() do
      [] ->
        Object.hex(it.sha)

      deps ->
        text = Enum.map_join(deps, "\n", fn p -> p <> ":" <> dep_sha(items, p) end)
        Base.encode16(:crypto.hash(:sha, Object.hex(it.sha) <> "\n" <> text), case: :lower)
    end
  end

  defp dep_sha(items, p) do
    case items[p] do
      %{sha: s} -> Object.hex(s)
      nil -> "missing"
    end
  end

  defp deps(it, pid, items), do: closure(pid, items, refs(pid, it), MapSet.new())

  defp closure(_pid, _items, [], seen), do: MapSet.to_list(seen)

  defp closure(pid, items, [p | rest], seen) do
    if MapSet.member?(seen, p) do
      closure(pid, items, rest, seen)
    else
      more = if it = items[p], do: refs(pid, it), else: []
      closure(pid, items, more ++ rest, MapSet.put(seen, p))
    end
  end

  @ui_import ~r/["']@ui\/([a-z0-9][a-z0-9_-]{0,63})/
  @kit_ref ~r/"kit"\s*:\s*"(ui\/survey_kit\/[a-z0-9][a-z0-9_-]{0,63})"/

  # the component and kit paths an item's files name, cached per tree id
  defp refs(pid, it) do
    Git.cached({:ui_refs, pid, it.sha}, fn ->
      pid
      |> files(it)
      |> Enum.flat_map(&file_refs/1)
      |> Enum.uniq()
    end)
  end

  defp file_refs({p, {_, body}}) do
    comps = for [_, n] <- Regex.scan(@ui_import, body), do: "ui/component/" <> n
    kit = if p == "ui.json", do: for([_, k] <- Regex.scan(@kit_ref, body), do: k), else: []
    comps ++ kit
  end

  @doc "Validates every item of `commit` (versions made as a side effect): `{:ok, %{path => {item, version}}}`."
  @spec validate_commit(String.t(), binary()) :: {:ok, map()} | {:error, String.t()}
  def validate_commit(pid, commit) do
    case scan(pid, commit) do
      {_items, [{path, msg} | _]} ->
        {:error, "#{path}: #{msg}"}

      {items, []} ->
        items
        |> Map.keys()
        |> Enum.sort()
        |> Enum.reduce_while({:ok, %{}}, &ensure_into(pid, commit, items, &1, &2))
    end
  end

  defp ensure_into(pid, commit, items, path, {:ok, acc}) do
    case ensure(pid, commit, path, items) do
      {:ok, row, v} -> {:cont, {:ok, Map.put(acc, path, {row, v})}}
      {:error, [d | _]} -> {:halt, {:error, first(d)}}
    end
  end

  @doc "`<file>:<line>: <message>` of a diagnostic."
  def first(d), do: "#{d["file"]}:#{d["line"]}: #{d["message"]}"

  # --- Ket.Scripts.GitDeploy plug-ins ------------------------------------------------------------------------

  @doc "GitDeploy tree check: `:ok` or `{:ng, \"ui invalid: <file>:<line>: <first error>\"}`."
  @spec check_tree(String.t(), map() | nil, binary()) :: :ok | {:ng, String.t()}
  def check_tree(pid, env, commit) do
    case validate_commit(pid, commit) do
      {:ok, versions} when env != nil -> budgets(versions)
      {:ok, _} -> :ok
      {:error, msg} -> {:ng, "ui invalid: " <> msg}
    end
  end

  # 19 §6.6: on an env branch (a deploy) an item over its budget refuses the push
  defp budgets(versions) do
    versions
    |> Enum.sort()
    |> Enum.find_value(:ok, fn {path, {row, v}} ->
      sizes = get_in(v.output, ["build", "sizes"]) || %{}
      kb = sizes["budget_kb"]
      total = sizes["total_gz"] || 0

      if is_integer(kb) and total > kb * 1024 do
        msg = Compile.over_budget(total, kb, row.kind)
        {:ng, "ui invalid: #{path}/ui.json:1: ui_over_budget: " <> msg}
      end
    end)
  end

  @doc """
  GitDeploy deploy gate: `{:request, why}` when the push to `env` changes UI items (`from` the deployed commit,
  `to` the new one) and the env is protected or the pusher lacks `ui:deploy`; nil otherwise.
  """
  @spec deploy_gate(map(), map(), binary() | nil, binary()) :: {:request, String.t()} | nil
  def deploy_gate(ctx, env, from, to) do
    pid = ctx.project.id

    cond do
      shas(pid, from) == shas(pid, to) ->
        nil

      protected?(env) ->
        {:request, "#{env.slug} requires approval for UI changes"}

      not Authz.can?(ctx.actor, "ui:deploy", Git.resource(ctx.project, env.id)) ->
        {:request, "the pusher lacks ui:deploy on #{env.slug}"}

      true ->
        nil
    end
  end

  defp shas(pid, commit) do
    {items, _} = scan(pid, commit)
    Map.new(items, fn {p, i} -> {p, i.sha} end)
  end

  @doc "Whether UI changes to `env` wait for approval (`ui:deploy` or `scripts:deploy` in `require_approval`)."
  def protected?(%{settings: %{} = st}),
    do: Enum.any?(List.wrap(st["require_approval"]), &(&1 in ["ui:deploy", "scripts:deploy"]))

  def protected?(_), do: false

  @doc "GitDeploy deploy hook: the env's `ui_env_versions` become the valid items of its deployed `commit`."
  @spec deployed(map(), binary()) :: :ok
  def deployed(env, commit) do
    pid = env.project_id
    {items, _} = scan(pid, commit)
    hex = Object.hex(commit)
    now = DateTime.utc_now()

    prev =
      Repo.all(from(e in EnvVersion, where: e.env_id == ^env.id)) |> Map.new(&{&1.item_id, &1})

    rows =
      for path <- Enum.sort(Map.keys(items)),
          row <- [env_row(env, {pid, commit, hex, now}, path, items, prev)],
          row != nil,
          do: row

    Repo.delete_all(from(e in EnvVersion, where: e.env_id == ^env.id))
    if rows != [], do: Repo.insert_all(EnvVersion, rows)
    Delivery.invalidate(env.id)
  end

  # an item that does not validate at `commit` (it reached the deployed ref without the tree check) keeps its
  # previous env version, with a warning, instead of silently falling back to the built-in UI
  defp env_row(env, {pid, commit, hex, now}, path, items, prev) do
    case ensure(pid, commit, path, items) do
      {:ok, row, v} ->
        %{env_id: env.id, item_id: row.id, version_id: v.id, commit_sha: hex, updated_at: now}

      {:error, [d | _]} ->
        Logger.warning(
          "ui_kit: #{path} in #{env.slug} is invalid, kept its previous version: #{first(d)}"
        )

        keep(prev[item_row(pid, path, items[path].kind).id])
    end
  end

  defp keep(nil), do: nil

  defp keep(e),
    do: %{
      env_id: e.env_id,
      item_id: e.item_id,
      version_id: e.version_id,
      commit_sha: e.commit_sha,
      updated_at: e.updated_at
    }
end

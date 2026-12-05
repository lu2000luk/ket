defmodule Ket.Scripts.ElixirHooks do
  @moduledoc """
  Elixir hooks loaded dynamically (03 §13, OD-08, ADR-46): operator-only, trusted modules implementing
  `Ket.Hooks`, compiled on the server into a per-version namespace and loaded into the running BEAM on every node,
  then unloaded again, all without a restart. No sandbox: authors are the install's trusted admins (R-1); the Ops
  require `instance:admin` (org owner/admin only, never a script or API key).

    * **Versions** (`elixir_hook_versions`, `scv_` ids): `create/3` builds the `.ex` files
      (`Ket.Scripts.ElixirHooks.Build`), stores the `[{module, beam}]` archive in `Ket.Storage` at
      `script-bundles/<sha256>` and records the manifest (hook ids checked against the catalog) and diagnostics.
      `load/2` loads it on every node (PubSub `scripts:elixir_hooks`; each node fetches and sha-checks the archive)
      and marks it loaded, so nodes also load it at boot; `unload/3` reverses that, optionally after a delay.
    * **Dispatch**: a handler target `%{runtime: :elixir, version_key: scv_id, ...}` in an env's registry runs the
      loaded module in-process (`Ket.Scripts.ElixirHooks.Runner`) with the same variants, fail modes, effects and
      result validation, breaker and observability as JS. The registry gets them from deployments: a script with
      `runtime: elixir` takes versions through `script_versions.create` (`build_script_version/2`: `.ex` files or a
      loaded plugin), which deploy, canary and roll back like JS ones; a node loads a deployed version's archive on
      its first dispatch. `handlers/3` builds such handlers straight from a loaded manifest.
    * **Plugins**: compiled OTP apps in `KET_PLUGINS_DIR` load at boot and on `reload_plugins/0`
      (`Ket.Scripts.ElixirHooks.Plugins`); their key is `plugin:<app>`. One version at a time: stable track only.
    * **ext functions**: `ext_functions/0` of a loaded module answers the bridge op `ext.call` (`utils.ext.<name>`).
    * `test/3` runs one hook of a version against a given ctx with a dry-run `Ket.Hooks.API` (writes captured).

  `KET_PLUGINS_ENABLED=false` turns all of it off: no plugin or version loads, and these functions answer
  `unavailable`.
  """
  use Supervisor

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo, Storage}
  alias Ket.Scripts.{Capabilities, Deployments, Hook, HookCatalog, Manifest}
  alias Ket.Scripts.Dispatch.{Effects, Result}
  alias Ket.Scripts.ElixirHooks.{Build, Loader, Runner, Version}
  alias Ket.Scripts.Version, as: ScriptVersion

  require Logger

  @slug ~r/\A[a-z][a-z0-9_-]{0,62}\z/
  @max_delay_ms 24 * 3_600_000

  @doc """
  Starts the task supervisor and the node's loader. Opts: `boot` (the `Ket.Config` list: `plugins_enabled`,
  `plugins_dir`), `load` (load the versions marked loaded from the app DB once it answers).
  """
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    boot = opts[:boot] || Application.get_env(:ket, :boot, [])
    enabled = Keyword.get(boot, :plugins_enabled, true)
    :persistent_term.put({__MODULE__, :enabled}, enabled)
    :persistent_term.put({__MODULE__, :plugins_dir}, boot[:plugins_dir])

    boot_load =
      if enabled and opts[:load],
        do: [Supervisor.child_spec({Task, &boot_load/0}, id: :boot_load, restart: :transient)],
        else: []

    Supervisor.init(
      [
        {Task.Supervisor, name: Ket.Scripts.ElixirHooks.TaskSup},
        {Loader, enabled: enabled, plugins_dir: boot[:plugins_dir], fetch: &fetch_archive/1}
      ] ++ boot_load,
      strategy: :rest_for_one
    )
  end

  @doc "Whether the feature is on (`KET_PLUGINS_ENABLED`, default true)."
  def enabled?, do: :persistent_term.get({__MODULE__, :enabled}, true)

  defp enabled do
    if enabled?(),
      do: :ok,
      else:
        {:error,
         Error.new(:unavailable, "Elixir hooks are turned off (KET_PLUGINS_ENABLED=false)")}
  end

  # --- versions ----------------------------------------------------------------------------------------------

  @doc """
  Builds a new version of the Elixir hook script `slug` of the project: `attrs` has `slug`, `files`
  (`%{"hooks.ex" => source}`, entry module `Hooks`) and an optional `message`. A failed build is stored too
  (`status: "failed"` with its diagnostics), like a JS version.
  """
  @spec create(map(), map(), String.t()) :: {:ok, Version.t()} | {:error, Error.t()}
  def create(%{project_id: prj}, attrs, created_by) when is_binary(prj) do
    slug = attrs[:slug] || attrs["slug"]
    files = attrs[:files] || attrs["files"]

    with :ok <- enabled(),
         :ok <- check_slug(slug) do
      id = Ket.ID.generate("scv")

      base = %Version{
        id: id,
        project_id: prj,
        slug: slug,
        number: next_number(prj, slug),
        source_sha256: source_sha(files),
        message: attrs[:message] || attrs["message"],
        created_by: created_by,
        manifest: %{},
        diagnostics: []
      }

      id |> Build.run(files) |> insert(base)
    end
  end

  defp insert({:ok, b}, base) do
    with {:ok, _} <- store(b) do
      Repo.insert(%{
        base
        | status: "ready",
          elixir_module: b.namespace,
          bundle_sha256: b.sha256,
          bundle_bytes: b.bytes,
          manifest: b.manifest,
          diagnostics: b.diagnostics
      })
    end
  end

  defp insert({:failed, diagnostics}, base),
    do: Repo.insert(%{base | status: "failed", diagnostics: diagnostics})

  defp check_slug(slug) do
    if is_binary(slug) and Regex.match?(@slug, slug),
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "slug must be lowercase letters, digits, - or _ (max 63)")}
  end

  defp next_number(prj, slug) do
    (Repo.one(
       from(v in Version, where: v.project_id == ^prj and v.slug == ^slug, select: max(v.number))
     ) || 0) + 1
  end

  defp source_sha(files) when is_map(files),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(Enum.sort(files)))
      |> Base.encode16(case: :lower)

  defp source_sha(_), do: :crypto.hash(:sha256, "") |> Base.encode16(case: :lower)

  defp bundle_key(sha), do: "script-bundles/" <> sha

  defp store(b) do
    case Storage.put(bundle_key(b.sha256), b.archive) do
      {:ok, _} = ok ->
        ok

      {:error, reason} ->
        {:error, Error.new(:unavailable, "could not store the build: #{inspect(reason)}")}
    end
  end

  @doc false
  # the loader's way to an archive: from storage, checked against its sha
  def fetch_archive(%{sha256: sha}) when is_binary(sha) do
    case Storage.get(bundle_key(sha)) do
      {:ok, bin} ->
        if :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower) == sha,
          do: {:ok, bin},
          else:
            {:error,
             Error.new(:script_load_error, "stored archive #{sha} does not match its hash")}

      {:error, reason} ->
        {:error,
         Error.new(:script_load_error, "archive #{sha} is not in storage (#{inspect(reason)})")}
    end
  end

  @doc "The versions of the project, oldest first, paged (`limit`, `after`); opt `slug` filters one script."
  @spec page(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(prj, opts) do
    q = from(v in Version, where: v.project_id == ^prj)
    q = if s = opts[:slug], do: from(v in q, where: v.slug == ^s), else: q
    Repo.Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "A version of the project, or `not_found`."
  @spec get(String.t(), String.t()) :: {:ok, Version.t()} | {:error, Error.t()}
  def get(prj, id) do
    with {:ok, _} <- decode(id),
         %Version{} = v <- Repo.get_by(Version, id: id, project_id: prj) do
      {:ok, v}
    else
      _ -> {:error, Error.new(:not_found, "Elixir hook version not found")}
    end
  end

  defp decode(id) when is_binary(id), do: Ket.ID.decode(id, "scv")
  defp decode(_), do: :error

  @doc """
  Loads a ready version on this node (synchronously: a load error fails the call) and on every other node, and
  marks it loaded so nodes load it at boot. Loading a loaded version reloads it.
  """
  @spec load(String.t(), String.t()) :: {:ok, Version.t()} | {:error, Error.t()}
  def load(prj, id) do
    with :ok <- enabled(),
         {:ok, v} <- get(prj, id),
         :ok <- ready(v),
         {:ok, archive} <- fetch_archive(%{sha256: v.bundle_sha256}),
         {:ok, _entry} <- Loader.load(v.id, archive, %{sha256: v.bundle_sha256}),
         {:ok, v} <- Repo.update(Ecto.Changeset.change(v, loaded: true)) do
      Repo.after_commit(fn ->
        broadcast(
          {:elixir_hooks, :load, v.id, %{sha256: v.bundle_sha256}, %{sha256: v.bundle_sha256}}
        )
      end)

      {:ok, v}
    end
  end

  defp ready(%Version{status: "ready"}), do: :ok

  defp ready(%Version{}),
    do: {:error, Error.new(:conflict, "the version failed to build; fix it and create a new one")}

  @doc """
  Unloads a version on every node and clears its loaded flag. With `delay_ms` (at most 24 h) nodes keep it that
  long first (03 §13: after its last deployment ends). In-flight invocations finish on the code they started on.
  """
  @spec unload(String.t(), String.t(), non_neg_integer()) ::
          {:ok, Version.t()} | {:error, Error.t()}
  def unload(prj, id, delay_ms \\ 0) do
    with :ok <- check_delay(delay_ms),
         {:ok, v} <- get(prj, id),
         {:ok, v} <- Repo.update(Ecto.Changeset.change(v, loaded: false)) do
      :ok = Loader.unload(v.id, delay_ms)
      Repo.after_commit(fn -> broadcast({:elixir_hooks, :unload, v.id, delay_ms}) end)
      {:ok, v}
    end
  end

  defp check_delay(d) when is_integer(d) and d >= 0 and d <= @max_delay_ms, do: :ok
  defp check_delay(_), do: {:error, Error.new(:invalid_input, "delay_ms must be 0..86400000")}

  @doc "Deletes an unloaded version and its stored archive."
  @spec delete(String.t(), String.t()) :: {:ok, Version.t()} | {:error, Error.t()}
  def delete(prj, id) do
    with {:ok, v} <- get(prj, id),
         :ok <-
           if(v.loaded, do: {:error, Error.new(:conflict, "unload the version first")}, else: :ok),
         {:ok, v} <- Repo.delete(v) do
      if v.bundle_sha256, do: Repo.after_commit(fn -> drop_archive(v.bundle_sha256) end)
      {:ok, v}
    end
  end

  defp drop_archive(sha) do
    unless Repo.exists?(from(o in Version, where: o.bundle_sha256 == ^sha)),
      do: Storage.delete(bundle_key(sha))
  end

  @doc "Whether `key` (a version id or `plugin:<app>`) is loaded on this node."
  def loaded?(key), do: Loader.fetch(key) != nil

  @doc "What this node has loaded: `[%{key, kind, module, app, loaded_at, hooks, ext_functions}]`."
  def loaded do
    for e <- Loader.entries(), do: summary(e)
  end

  defp summary(e),
    do: %{
      key: e.key,
      kind: e.kind,
      module: inspect(e.module),
      app: e.app,
      loaded_at: e.loaded_at,
      hooks: Enum.map(e.manifest["hooks"], & &1["id"]),
      ext_functions: e.manifest["ext_functions"]
    }

  @doc "Loads the versions marked loaded (boot; retried until the app DB answers)."
  def boot_load(attempt \\ 0) do
    versions = Repo.all(from(v in Version, where: v.loaded == true and v.status == "ready"))

    for v <- versions do
      with {:ok, archive} <- fetch_archive(%{sha256: v.bundle_sha256}),
           {:ok, _} <- Loader.load(v.id, archive, %{sha256: v.bundle_sha256}) do
        :ok
      else
        {:error, e} -> Logger.error("Elixir hook #{v.id} did not load at boot: #{e.message}")
      end
    end

    :ok
  rescue
    e ->
      # the app DB may still be migrating: back off and retry (at most every 30 s)
      if attempt == 0,
        do: Logger.warning("Elixir hooks wait for the app DB: #{Exception.message(e)}")

      Process.sleep(min(1_000 * (attempt + 1), 30_000))
      boot_load(attempt + 1)
  end

  defp broadcast(msg) do
    if Process.whereis(Ket.PubSub),
      do:
        Phoenix.PubSub.broadcast_from(
          Ket.PubSub,
          Process.whereis(Loader) || self(),
          Loader.topic(),
          msg
        )

    :ok
  end

  # --- dispatch ----------------------------------------------------------------------------------------------

  @doc """
  The registry handlers (`Ket.Scripts.Dispatch.install/2`) of a loaded version or plugin, `%{hook_id => [handler]}`,
  from its manifest, without a deployment (deployed ones come from `Ket.Scripts.Deployments.fetch/1`). `target` adds to each stable target (`deployment_id`, `capabilities`, `on_behalf_of`); opts
  `script_id` and `canary` (`{target, canary_bp}`) as for JS handlers.
  shortcut: a `when` option is not compiled into a prefilter until the deploy pipeline (#52) compiles KEX for both
  runtimes; handlers run unfiltered.
  """
  @spec handlers(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def handlers(key, target \\ %{}, opts \\ []) do
    case Loader.fetch(key) do
      nil ->
        {:error, Error.new(:not_found, "#{key} is not loaded on this node")}

      entry ->
        script = opts[:script] || script_name(entry)

        stable =
          Map.merge(
            %{
              deployment_id: nil,
              scv_id: key,
              capabilities: grant_list(entry.manifest["capabilities"])
            },
            target
          )
          |> Map.merge(%{runtime: :elixir, version_key: key})

        {canary, bp} =
          case opts[:canary] do
            {%{} = t, bp} -> {Map.merge(t, %{runtime: :elixir}), bp}
            _ -> {nil, 0}
          end

        {:ok,
         Map.new(entry.manifest["hooks"], fn %{"id" => id, "options" => o} ->
           {id,
            [
              Map.merge(
                %{
                  script: script,
                  script_id: opts[:script_id] || "scr_" <> script,
                  priority: o["priority"] || 0,
                  stable: stable,
                  canary: canary,
                  canary_bp: bp
                },
                handler_options(o)
              )
            ]}
         end)}
    end
  end

  defp script_name(%{kind: :plugin, app: app}), do: app
  defp script_name(%{key: key}), do: key

  # the option shapes the dispatcher and the edge read, mapped as for a JS deployment
  defp handler_options(o) do
    o
    |> Build.js_options()
    |> Deployments.handler_options()
    |> Map.merge(%{durable: o["durable"] == true, decide: o["decide"] == true})
    |> Map.reject(fn {_, v} -> v == nil end)
  end

  @doc false
  # the bridge permissions of a manifest's capabilities: a list as is, a capability map as a deployment grants it
  def grant_list(caps) when is_map(caps), do: Capabilities.grants(caps)
  def grant_list(caps) when is_list(caps), do: caps
  def grant_list(_), do: []

  @leveled ~w(kv users computed policies flags cohorts insights sql)

  @doc false
  # the capability map (03 §9.4) of a manifest's capabilities, which a deployment stores and diffs
  def caps_map(caps) when is_map(caps), do: Capabilities.validate(caps)

  def caps_map(caps) when is_list(caps) do
    Enum.reduce_while(caps, {:ok, %{}}, fn cap, {:ok, acc} ->
      case cap_entry(cap) do
        [_ | _] = entries ->
          {:cont, {:ok, Enum.reduce(entries, acc, &put_cap/2)}}

        [] ->
          {:halt,
           {:error, "capability #{cap} has no deployment grant: use the capability map form"}}
      end
    end)
    |> case do
      {:ok, map} -> Capabilities.validate(map)
      error -> error
    end
  end

  def caps_map(_), do: {:ok, %{}}

  # the inverse of Capabilities.grants/1 for the permissions it yields
  @grant_caps %{
    "events:write" => {"events", "*"},
    "jobs:write" => {"jobs", true},
    "offers:write" => {"offers", true},
    # journeys.enroll and messages.send both need messaging:send (R-28)
    "messaging:send" => [{"journeys", true}, {"messaging", true}],
    "pii:read" => {"pii", true},
    "ai:read" => {"ai", ["decide"]},
    "ai:write" => {"ai", ["complete"]}
  }

  defp cap_entry(cap) do
    case String.split(cap, ":") do
      [k, l] when k in @leveled and l in ~w(read write) -> [{k, l}]
      _ -> List.wrap(@grant_caps[cap])
    end
  end

  defp put_cap({k, v}, acc), do: Map.update(acc, k, v, &merge_cap(&1, v))

  defp merge_cap(a, b) when is_list(a), do: Enum.uniq(a ++ b)
  defp merge_cap(a, b) when is_binary(a), do: if("write" in [a, b], do: "write", else: a)
  defp merge_cap(a, _b), do: a

  # --- deployable versions (script_versions of a runtime: elixir script) ------------------------------------

  @doc """
  Builds `v`, the new `building` row of `script_versions` of an `elixir` script (`Ket.Scripts.Store`), from
  `input`: `files` (compiled like `create/3`, the archive stored, version key `v.id`) or `plugin` (an app loaded
  from `KET_PLUGINS_DIR` on this node, version key `plugin:<app>`, stable track only). The manifest is stored in
  the JS shape (hook options renamed, capabilities as a map) and checked like a JS one, with its `script_hooks`
  rows, so deployments, canaries, rollbacks and the registry treat both runtimes alike. Synchronous: the row is
  `ready` or `failed` when this returns.
  """
  @spec build_script_version(ScriptVersion.t(), map()) ::
          {:ok, ScriptVersion.t()} | {:error, Error.t()}
  def build_script_version(%ScriptVersion{} = v, input) do
    with :ok <- enabled() do
      case script_build(v, input) do
        {:ok, attrs, m, diags} -> script_manifest(v, attrs, m, diags)
        {:failed, diags} -> script_failed(v, diags)
        {:error, _} = e -> e
      end
    end
  end

  defp script_build(_v, %{plugin: app}) when is_binary(app) do
    case Loader.fetch("plugin:" <> app) do
      %{kind: :plugin, manifest: m} -> {:ok, %{elixir_module: "plugin:" <> app}, m, []}
      _ -> {:error, Error.new(:not_found, "plugin #{app} is not loaded on this node")}
    end
  end

  defp script_build(v, input) do
    with {:ok, b} <- Build.run(v.id, input[:files]),
         {:ok, _} <- store(b) do
      attrs = %{
        elixir_module: b.namespace,
        bundle_sha256: Base.decode16!(b.sha256, case: :lower),
        bundle_bytes: b.bytes
      }

      {:ok, attrs, b.manifest, b.diagnostics}
    end
  end

  defp script_manifest(v, attrs, m, diags) do
    with {:ok, caps} <- caps_map(m["capabilities"]),
         {:ok, manifest, rows, warnings} <-
           Manifest.check(%{"hooks" => Build.js_hooks(m["hooks"]), "capabilities" => caps}) do
      rows = for r <- rows, do: Map.put(r, :script_version_id, v.id)
      {_, _} = Repo.insert_all(Hook, rows)

      Repo.update(
        Ecto.Changeset.change(
          v,
          Map.merge(attrs, %{
            status: :ready,
            manifest:
              Map.merge(manifest, %{
                "runtime" => "elixir",
                "ext_functions" => m["ext_functions"] || []
              }),
            diagnostics: diags ++ warnings
          })
        )
      )
    else
      {:error, msg} when is_binary(msg) ->
        script_failed(
          v,
          diags ++ [%{"source" => "manifest", "severity" => "error", "message" => msg}]
        )

      {:error, errors} ->
        script_failed(v, diags ++ errors)
    end
  end

  defp script_failed(v, diags),
    do: Repo.update(Ecto.Changeset.change(v, status: :failed, diagnostics: diags))

  # --- test (dry run) ----------------------------------------------------------------------------------------

  @doc """
  Runs `hook` of version `id` once in environment `target` (`env_id`, `project_id`, `org_id`) with `ctx`, through
  a dry-run `Ket.Hooks.API`: reads run, writes are captured as `would_do`. A version not loaded on this node is
  loaded for the call and unloaded after. Opts: `capabilities` (default the manifest's), `timeout_ms`.
  """
  @spec test(map(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def test(%{project_id: prj, env_id: env, org_id: org}, id, opts) do
    hook = opts[:hook]

    with :ok <- enabled(),
         {:ok, v} <- get(prj, id),
         :ok <- ready(v),
         :ok <- in_manifest(v, hook),
         {:ok, parsed} <- HookCatalog.parse_id(hook),
         {:ok, family} <- family(parsed.family),
         variant = HookCatalog.variant(family, parsed.variant),
         {:ok, temporary?} <-
           Loader.load_temp(v.id, fn -> fetch_archive(%{sha256: v.bundle_sha256}) end, %{
             sha256: v.bundle_sha256
           }) do
      timeout = min(opts[:timeout_ms] || variant.default_timeout_ms, variant.max_timeout_ms)

      bridge = %{
        env_id: env,
        project_id: prj,
        org_id: org,
        scv_id: v.id,
        capabilities: dry_run_grants(opts[:capabilities] || v.manifest["capabilities"]),
        variant: parsed.variant,
        hook: hook,
        family: parsed.family,
        ops_allowed: variant.ops_allowed,
        limits: variant.limits,
        script: v.slug,
        deployment_id: nil
      }

      t0 = System.monotonic_time(:microsecond)

      res =
        try do
          Runner.invoke(v.id, hook, opts[:ctx] || %{},
            deadline_ms: timeout,
            bridge_ctx: bridge,
            dry_run: true
          )
        after
          if temporary?, do: Loader.release_temp(v.id)
        end

      {:ok, report(res, variant, System.monotonic_time(:microsecond) - t0)}
    end
  end

  @doc false
  # writes are captured, so a dry run needs read grants only: appdb.query (an op without a write capability) then
  # cannot write through a connectors:write or appdb:<name>:write grant
  def dry_run_grants(caps),
    do: caps |> grant_list() |> Enum.map(&String.replace_suffix(&1, ":write", ":read"))

  defp in_manifest(v, hook) do
    if Enum.any?(v.manifest["hooks"] || [], &(&1["id"] == hook)),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "the version does not handle #{inspect(hook)}")}
  end

  defp family(id) do
    case HookCatalog.family(id) do
      {:ok, f} -> {:ok, f}
      :error -> {:error, Error.new(:invalid_input, "unknown hook family #{id}")}
    end
  end

  defp report({:ok, %{"error" => err} = r}, _variant, us),
    do: base(r, us) |> Map.merge(%{status: "error", error: err})

  defp report({:ok, r}, variant, us) do
    effects_ok =
      match?({:ok, _}, Effects.apply(variant.effects_allowed, r["effects"] || [], :return))

    result_ok = Result.valid?(variant.result_schema, r["result"])

    status =
      cond do
        not result_ok -> "invalid_result"
        not effects_ok -> "effect_rejected"
        true -> "ok"
      end

    base(r, us) |> Map.merge(%{status: status, result: r["result"], error: nil})
  end

  defp report({:error, %Error{code: code, message: msg}}, _variant, us) do
    status = %{script_timeout: "timeout", script_killed: "killed"}[code] || "error"

    %{
      status: status,
      result: nil,
      effects: [],
      logs: [],
      would_do: [],
      error: %{"name" => Atom.to_string(code), "message" => msg},
      duration_us: us
    }
  end

  defp base(r, us),
    do: %{
      result: nil,
      effects: r["effects"] || [],
      logs: r["logs"] || [],
      would_do: r["would_do"] || [],
      duration_us: us
    }

  # --- plugins -----------------------------------------------------------------------------------------------

  @doc "The plugin directory (`KET_PLUGINS_DIR`), or nil."
  def plugins_dir, do: :persistent_term.get({__MODULE__, :plugins_dir}, nil)

  @doc "The plugins of `KET_PLUGINS_DIR` as this node last loaded them (one report per app directory)."
  @spec plugins() :: [map()]
  def plugins, do: Loader.plugins()

  @doc "Unloads every plugin and loads `KET_PLUGINS_DIR` again, on this node and every other one."
  @spec reload_plugins() :: {:ok, [map()]} | {:error, Error.t()}
  def reload_plugins do
    with :ok <- enabled(),
         dir when is_binary(dir) <- plugins_dir() do
      reports = Loader.reload_plugins(dir)
      Repo.after_commit(fn -> broadcast({:elixir_hooks, :reload_plugins, dir}) end)
      {:ok, reports}
    else
      nil ->
        {:error, Error.new(:unavailable, "no plugin directory is configured (KET_PLUGINS_DIR)")}

      error ->
        error
    end
  end

  @doc false
  # tests: point this node at another plugin directory
  def put_plugins_dir(dir), do: :persistent_term.put({__MODULE__, :plugins_dir}, dir)
end

defmodule Ket.AI.RequestPresets do
  @moduledoc """
  Request presets (04 §25.1): a project-level named request template (`Ket.AI.RequestPreset`) with immutable
  versions and per-environment labels, like prompts (§15.1). A template holds `model` (an alias, direct name or
  `ket.auto`, variant suffixes allowed), `provider` (OpenRouter `provider{}` preferences), `params` (request fields),
  `system` (system prompt), `plugins`, `transforms`, `guardrails` and `log_level`.

  Use: `model: "@preset/<name>"` (the template's model), or `preset: "<name>"` next to a model (the request's model
  wins). Either reference may end in `@<label>` (that environment's label) or `@<version>`; without one the latest
  version applies. `expand/2` merges a template into a parsed request: request fields win (`params` are defaults,
  `provider{}` merges key by key, `plugins`, `transforms` and the system prompt apply only when the request has none),
  but the template's guardrails are always kept: a request's `guardrails` list adds to them and never removes one.

  The env AI snapshot (`Ket.AI.Snapshot`) holds `compiled/2`; changes flush it after commit.
  """
  import Ecto.Query

  alias Ket.AI.{RequestPreset, RequestPresetLabel, RequestPresetVersion, Snapshot}
  alias Ket.{Error, Repo, Tenancy}

  @name ~r/\A[A-Za-z0-9][A-Za-z0-9_.\-]{0,127}\z/
  @label ~r/\A[a-z][a-z0-9_\-]{0,63}\z/
  @fields ~w(model provider params system plugins transforms guardrails log_level)
  @log_levels ~w(none metadata full)
  @max_template_bytes 65_536
  # request fields Ket owns: a preset may not change the transport or nest presets
  @fixed_params ~w(model stream preset)

  @type view :: %{
          preset: RequestPreset.t(),
          version: RequestPresetVersion.t(),
          labels: [RequestPresetLabel.t()]
        }

  @doc "The template fields."
  def fields, do: @fields

  @doc "The `log_level` values."
  def log_levels, do: @log_levels

  # --- reads ------------------------------------------------------------------------------------------------------

  @doc """
  A page of the project's presets by name, each with its latest version and labels, and the count of matches;
  `opts[:q]` searches name and description.
  """
  @spec list(String.t(), keyword()) ::
          {:ok, {[view()], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def list(project_id, opts) do
    with {:ok, {page, next, total}} <-
           project_id
           |> live()
           |> Repo.Page.search([:name, :description], opts[:q])
           |> Repo.Page.counted([asc: :name], opts[:limit], opts[:after]) do
      {:ok, {Enum.map(page, &view(&1, nil)), next, total}}
    end
  end

  @doc "One preset by `pst_` id or name, at `version` (default the latest)."
  @spec get(String.t(), String.t(), pos_integer() | nil) :: {:ok, view()} | {:error, Error.t()}
  def get(project_id, ref, version \\ nil) do
    with {:ok, p} <- find(project_id, ref),
         {:ok, _} <- version_row(p, version || p.latest_version),
         do: {:ok, view(p, version)}
  end

  @doc "A page of a preset's versions, newest first."
  @spec versions(String.t(), String.t(), keyword()) ::
          {:ok, {[RequestPresetVersion.t()], String.t() | nil}} | {:error, Error.t()}
  def versions(project_id, ref, opts) do
    with {:ok, p} <- find(project_id, ref) do
      from(v in RequestPresetVersion, where: v.preset_id == ^p.id)
      |> Repo.Page.query([desc: :version], opts[:limit], opts[:after])
    end
  end

  defp live(project_id),
    do: from(p in RequestPreset, where: p.project_id == ^project_id and is_nil(p.deleted_at))

  defp find(project_id, "pst_" <> _ = id) do
    case Repo.one(from(p in live(project_id), where: p.id == ^id)) do
      nil -> {:error, Error.new(:not_found, "no preset #{inspect(id)} in this project")}
      p -> {:ok, p}
    end
  end

  defp find(project_id, name) when is_binary(name) do
    case Repo.one(from(p in live(project_id), where: p.name == ^name)) do
      nil -> {:error, Error.new(:not_found, "no preset #{inspect(name)} in this project")}
      p -> {:ok, p}
    end
  end

  defp find(_project_id, _), do: {:error, Error.new(:invalid_input, "preset is an id or a name")}

  # update's read-modify-write of latest_version: concurrent updates serialise instead of racing to a PK error
  # (SQLite's write transaction already serialises)
  defp find(project_id, ref, :lock) do
    with {:ok, p} <- find(project_id, ref) do
      if Repo.dialect() == :postgres,
        do: {:ok, Repo.one!(from(r in RequestPreset, where: r.id == ^p.id, lock: "FOR UPDATE"))},
        else: {:ok, p}
    end
  end

  defp version_row(p, n) do
    case Repo.get_by(RequestPresetVersion, preset_id: p.id, version: n) do
      nil -> {:error, Error.new(:not_found, "preset #{p.name} has no version #{inspect(n)}")}
      v -> {:ok, v}
    end
  end

  defp view(p, version) do
    {:ok, v} = version_row(p, version || p.latest_version)

    labels =
      Repo.all(
        from(l in RequestPresetLabel,
          where: l.preset_id == ^p.id,
          order_by: [asc: l.env_id, asc: l.label]
        )
      )

    %{preset: p, version: v, labels: labels}
  end

  # --- writes -----------------------------------------------------------------------------------------------------

  @doc """
  Creates a preset (version 1). `attrs`: `name` (`[A-Za-z0-9][A-Za-z0-9_.-]{0,127}`), `description`, `note` (the
  version's change note) and the template fields of `fields/0`.
  """
  @spec create(String.t(), map()) :: {:ok, view()} | {:error, Error.t()}
  def create(project_id, attrs) do
    attrs = stringify(attrs)

    with :ok <- name(attrs["name"]),
         :ok <- text(attrs, "description", 2000),
         :ok <- text(attrs, "note", 2000),
         {:ok, template} <- template(Map.take(attrs, @fields)) do
      tx(fn -> insert_preset(project_id, attrs, template) end)
    end
  end

  defp insert_preset(project_id, attrs, template) do
    with {:ok, p} <-
           %RequestPreset{
             project_id: project_id,
             name: attrs["name"],
             description: attrs["description"],
             latest_version: 1
           }
           |> Ecto.Changeset.change()
           |> Ecto.Changeset.unique_constraint([:project_id, :name])
           |> Repo.insert()
           |> taken(attrs["name"]) do
      insert_version(p.id, 1, template, attrs["note"])
      changed(project_id)
      {:ok, view(p, nil)}
    end
  end

  @doc """
  Updates a preset: `name`, `description`, and template fields (each given field replaces the latest version's,
  `nil` removes it). A changed template becomes a new immutable version; labels keep pointing where they were.
  Returns the view and the audit changes.
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, view(), map()} | {:error, Error.t()}
  def update(project_id, ref, attrs) do
    attrs = stringify(attrs)

    tx(fn -> locked_update(project_id, ref, attrs) end)
    |> case do
      {:ok, {view, changes}} -> {:ok, view, changes}
      e -> e
    end
  end

  defp locked_update(project_id, ref, attrs) do
    with {:ok, p} <- find(project_id, ref, :lock),
         :ok <- if(Map.has_key?(attrs, "name"), do: name(attrs["name"]), else: :ok),
         :ok <- text(attrs, "description", 2000),
         :ok <- text(attrs, "note", 2000),
         {:ok, latest} <- version_row(p, p.latest_version),
         {:ok, next} <- template(merge_template(latest.template, Map.take(attrs, @fields))) do
      apply_update(project_id, p, attrs, latest.template, next)
    end
  end

  # each given field replaces the latest template's, nil removes it
  defp merge_template(latest, given),
    do: latest |> Map.merge(given) |> Map.reject(fn {_, v} -> is_nil(v) end)

  # writes the update of `p` whose latest template was `prev` and becomes `next`; `{:ok, {view, changes}}`
  defp apply_update(project_id, p, attrs, prev, next) do
    bump? = next != prev
    n = if bump?, do: p.latest_version + 1, else: p.latest_version
    if bump?, do: insert_version(p.id, n, next, attrs["note"])

    fields =
      %{latest_version: n}
      |> put_if(attrs, "name", :name)
      |> put_if(attrs, "description", :description)

    with {:ok, updated} <-
           p
           |> Ecto.Changeset.change(fields)
           |> Ecto.Changeset.unique_constraint([:project_id, :name])
           |> Repo.update()
           |> taken(attrs["name"]) do
      changed(project_id)

      changes =
        for f <- [:name, :description, :latest_version],
            Map.get(p, f) != Map.get(updated, f),
            into: %{},
            do: {f, [Map.get(p, f), Map.get(updated, f)]}

      changes = if bump?, do: Map.put(changes, :template, [prev, next]), else: changes
      {:ok, {view(updated, nil), changes}}
    end
  end

  @doc "Soft-deletes a preset and drops its labels (versions stay for the audit trail)."
  @spec delete(String.t(), String.t()) :: {:ok, view()} | {:error, Error.t()}
  def delete(project_id, ref) do
    tx(fn ->
      with {:ok, p} <- find(project_id, ref) do
        v = view(p, nil)

        Repo.update_all(from(r in RequestPreset, where: r.id == ^p.id),
          set: [deleted_at: DateTime.utc_now()]
        )

        Repo.delete_all(from(l in RequestPresetLabel, where: l.preset_id == ^p.id))
        changed(project_id)
        {:ok, v}
      end
    end)
  end

  @doc """
  Points `label` (`[a-z][a-z0-9_-]{0,63}`, e.g. `production`) of the preset at `version` in `env_id`; moving it back
  is the rollback. Returns `{label_row, previous_version_or_nil}`.
  """
  @spec set_label(String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, {RequestPresetLabel.t(), pos_integer() | nil}} | {:error, Error.t()}
  def set_label(env_id, ref, label, version) do
    with {:ok, env} <- env(env_id),
         :ok <- label(label) do
      tx(fn -> put_label(env.project_id, env_id, ref, label, version) end)
    end
  end

  defp put_label(project_id, env_id, ref, label, version) do
    with {:ok, p} <- find(project_id, ref),
         {:ok, _} <- version_row(p, version) do
      prev = Repo.get_by(RequestPresetLabel, preset_id: p.id, env_id: env_id, label: label)

      row = %RequestPresetLabel{
        preset_id: p.id,
        env_id: env_id,
        label: label,
        version: version,
        updated_at: DateTime.utc_now()
      }

      Repo.insert!(row,
        on_conflict: {:replace, [:version, :updated_at]},
        conflict_target: [:preset_id, :env_id, :label]
      )

      env_changed(env_id)
      {:ok, {row, prev && prev.version}}
    end
  end

  @doc "Removes a label of the preset in `env_id`; returns the removed row."
  @spec delete_label(String.t(), String.t(), String.t()) ::
          {:ok, RequestPresetLabel.t()} | {:error, Error.t()}
  def delete_label(env_id, ref, label) do
    with {:ok, env} <- env(env_id) do
      tx(fn -> remove_label(env.project_id, env_id, ref, label) end)
    end
  end

  defp remove_label(project_id, env_id, ref, label) do
    with {:ok, p} <- find(project_id, ref) do
      case Repo.get_by(RequestPresetLabel, preset_id: p.id, env_id: env_id, label: label) do
        nil ->
          {:error, Error.new(:not_found, "preset #{p.name} has no label #{inspect(label)} here")}

        row ->
          Repo.delete!(row)
          env_changed(env_id)
          {:ok, row}
      end
    end
  end

  defp insert_version(preset_id, n, template, note),
    do:
      Repo.insert!(%RequestPresetVersion{
        preset_id: preset_id,
        version: n,
        template: template,
        note: note,
        inserted_at: DateTime.utc_now()
      })

  defp put_if(fields, attrs, key, field),
    do: if(Map.has_key?(attrs, key), do: Map.put(fields, field, attrs[key]), else: fields)

  defp taken({:error, %Ecto.Changeset{}}, name),
    do: {:error, Error.new(:conflict, "a preset named #{inspect(name)} exists in this project")}

  defp taken(other, _name), do: other

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)}")}
      e -> {:ok, e}
    end
  end

  # --- validation -------------------------------------------------------------------------------------------------

  defp name(s) when is_binary(s) do
    if Regex.match?(@name, s),
      do: :ok,
      else: bad("name is 1 to 128 of [A-Za-z0-9_.-], starting with a letter or digit")
  end

  defp name(_), do: bad("name is required")

  defp label(s) when is_binary(s) do
    if Regex.match?(@label, s),
      do: :ok,
      else: bad("label is 1 to 64 of [a-z0-9_-], starting with a letter")
  end

  defp label(_), do: bad("label is a string")

  defp text(attrs, f, max) do
    case attrs[f] do
      nil ->
        :ok

      v when is_binary(v) ->
        if String.length(v) <= max, do: :ok, else: bad("#{f} is at most #{max} characters")

      _ ->
        bad("#{f} is a string")
    end
  end

  @doc false
  # `{:ok, normalized}` or `invalid_input`: the stored form of a template (string keys, nils dropped)
  def template(t) when is_map(t) do
    # one JSON round trip: string keys all the way down, as the stored form reads back
    json = t |> Map.reject(fn {_, v} -> is_nil(v) end) |> Jason.encode!()
    t = Jason.decode!(json)

    checks = [
      {"model", &model?/1, "a model name of at most 512 bytes (not another @preset/)"},
      {"provider", &is_map/1, "an object (OpenRouter provider preferences)"},
      {"params", &params?/1, "an object without #{Enum.join(@fixed_params, ", ")}"},
      {"system", &(is_binary(&1) and byte_size(&1) <= 32_768), "a string of at most 32768 bytes"},
      {"plugins", &plugins?/1, "a list of at most 20 objects with a string id"},
      {"transforms", &strings?(&1, 20), "a list of at most 20 strings"},
      {"guardrails", &strings?(&1, 50), "a list of at most 50 guardrail ids or names"},
      {"log_level", &(&1 in @log_levels), "one of #{Enum.join(@log_levels, ", ")}"}
    ]

    cond do
      (extra = Map.keys(t) -- @fields) != [] ->
        bad("unknown template fields #{Enum.join(extra, ", ")}")

      (failed = Enum.find(checks, fn {k, ok?, _} -> Map.has_key?(t, k) and not ok?.(t[k]) end)) !=
          nil ->
        {k, _, msg} = failed
        bad("#{k} is #{msg}")

      byte_size(json) > @max_template_bytes ->
        bad("the template is over #{@max_template_bytes} bytes")

      true ->
        {:ok, t}
    end
  end

  def template(_), do: bad("the template is an object")

  defp model?(m),
    do: is_binary(m) and byte_size(m) <= 512 and not String.starts_with?(m, "@preset/")

  defp params?(m) when is_map(m),
    do: not Enum.any?(Map.keys(m), &(to_string(&1) in @fixed_params))

  defp params?(_), do: false

  defp plugins?(l) when is_list(l) and length(l) <= 20,
    do: Enum.all?(l, &(is_map(&1) and is_binary(&1["id"])))

  defp plugins?(_), do: false

  defp strings?(l, max) when is_list(l) and length(l) <= max,
    do: Enum.all?(l, &(is_binary(&1) and byte_size(&1) in 1..128))

  defp strings?(_, _), do: false

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  # --- hot path ---------------------------------------------------------------------------------------------------

  @doc """
  The presets of `project_id` for `env_id` (read by `Ket.AI.Snapshot`): `%{name => %{id, name, latest, versions:
  %{n => template}, labels: %{label => n}}}` holding the latest version and every version this environment labels.
  """
  @spec compiled(String.t(), String.t()) :: %{String.t() => map()}
  def compiled(project_id, env_id) do
    presets = Repo.all(live(project_id))

    if presets == [] do
      %{}
    else
      ids = Enum.map(presets, & &1.id)

      labels =
        Repo.all(
          from(l in RequestPresetLabel, where: l.env_id == ^env_id and l.preset_id in ^ids)
        )

      latest =
        Repo.all(
          from(v in RequestPresetVersion,
            join: p in RequestPreset,
            on: p.id == v.preset_id and p.latest_version == v.version,
            where: p.project_id == ^project_id and is_nil(p.deleted_at)
          )
        )

      labelled =
        Repo.all(
          from(v in RequestPresetVersion,
            join: l in RequestPresetLabel,
            on: l.preset_id == v.preset_id and l.version == v.version,
            where: l.env_id == ^env_id and l.preset_id in ^ids
          )
        )

      versions =
        Enum.group_by(latest ++ labelled, & &1.preset_id, &{&1.version, &1.template})

      by_label = Enum.group_by(labels, & &1.preset_id, &{&1.label, &1.version})

      Map.new(presets, fn p ->
        {p.name,
         %{
           id: p.id,
           name: p.name,
           latest: p.latest_version,
           versions: Map.new(Map.get(versions, p.id, [])),
           labels: Map.new(Map.get(by_label, p.id, []))
         }}
      end)
    end
  end

  @typedoc "What a request used: the preset, its version and label, and its guardrails and log level."
  @type used :: %{
          id: String.t(),
          name: String.t(),
          version: pos_integer(),
          label: String.t() | nil,
          template: map()
        }

  @doc """
  Applies the preset a parsed request names (`model: "@preset/<ref>"` or body `preset: "<ref>"`) to it:
  `{:ok, request, used_or_nil}`. Unknown presets, labels and versions are `unknown_model`. `kind` is the caller's
  key kind: only secret keys may pin `@<version>` (a public-key end user must not reach a version without the
  guardrails an admin added later); labels are set per environment by admins, so any caller may name them.
  """
  @spec expand(map(), map(), atom()) :: {:ok, map(), used() | nil} | {:error, Error.t()}
  def expand(snap, req, kind \\ :sk)

  def expand(snap, %{model: "@preset/" <> ref} = req, kind) do
    with {:ok, used} <- lookup(snap, ref, kind), do: {:ok, merge(req, used, :model), used}
  end

  def expand(snap, %{body: %{"preset" => ref}} = req, kind) when is_binary(ref) do
    with {:ok, used} <- lookup(snap, ref, kind), do: {:ok, merge(req, used, :field), used}
  end

  def expand(_snap, %{body: %{"preset" => p}}, _kind) when p not in [nil, :null],
    do: {:error, Error.new(:invalid_input, "preset is a preset name (optionally @<label>)")}

  def expand(_snap, req, _kind), do: {:ok, req, nil}

  defp lookup(snap, ref, kind) do
    {name, at} =
      case String.split(ref, "@", parts: 2) do
        [n, a] -> {n, a}
        [n] -> {n, nil}
      end

    with {:ok, p} <- preset(snap, name),
         {:ok, n, label} <- pick(p, at, kind),
         {:ok, t} <- template_of(p, n) do
      {:ok, %{id: p.id, name: p.name, version: n, label: label, template: nulls(t)}}
    end
  end

  defp preset(snap, name) do
    case Map.fetch(Map.get(snap, :presets, %{}), name) do
      {:ok, p} -> {:ok, p}
      :error -> {:error, Error.new(:unknown_model, "no preset #{inspect(name)} in this project")}
    end
  end

  defp pick(p, nil, _kind), do: {:ok, p.latest, nil}

  defp pick(p, at, kind) do
    case Integer.parse(at) do
      # versions run 1..latest: anything else never reaches the DB (nor overflows its integer column)
      {n, ""} when n > 0 and n <= p.latest and kind == :sk ->
        {:ok, n, nil}

      {n, ""} when n > 0 and n <= p.latest ->
        {:error,
         Error.new(
           :unknown_model,
           "preset version pins need a secret key; use a label or the latest"
         )}

      {_, ""} ->
        {:error, Error.new(:unknown_model, "preset #{p.name} has no version #{at}")}

      _ ->
        label_version(p, at)
    end
  end

  defp label_version(p, at) do
    case Map.fetch(p.labels, at) do
      {:ok, n} ->
        {:ok, n, at}

      :error ->
        {:error, Error.new(:unknown_model, "preset #{p.name} has no label #{inspect(at)} here")}
    end
  end

  # a version neither latest nor labelled here is read from the app DB (rare: explicit `@<n>` pins)
  defp template_of(p, n) do
    case Map.fetch(p.versions, n) do
      {:ok, t} ->
        {:ok, t}

      :error ->
        case Repo.get_by(RequestPresetVersion, preset_id: p.id, version: n) do
          nil -> {:error, Error.new(:unknown_model, "preset #{p.name} has no version #{n}")}
          v -> {:ok, v.template}
        end
    end
  end

  defp merge(req, used, via) do
    t = used.template

    model =
      case via do
        :model -> t["model"]
        :field -> req.model || t["model"]
      end

    body =
      if is_map(req.body) do
        req.body
        |> Map.delete("preset")
        |> then(&Map.merge(t["params"] || %{}, &1))
        |> provider(t["provider"])
        |> default("plugins", t["plugins"])
        |> default("transforms", t["transforms"])
        |> system(req.format, t["system"])
        |> then(&if(model, do: Map.put(&1, "model", model), else: Map.delete(&1, "model")))
      end

    %{req | model: model, body: body}
  end

  # the request body is decoded with :json (null is :null) and encoded the same way, where nil would become "nil"
  defp nulls(nil), do: :null
  defp nulls(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, nulls(v)} end)
  defp nulls(l) when is_list(l), do: Enum.map(l, &nulls/1)
  defp nulls(v), do: v

  defp provider(body, nil), do: body

  defp provider(body, prefs) do
    case body["provider"] do
      %{} = mine -> Map.put(body, "provider", Map.merge(prefs, mine))
      _ -> Map.put(body, "provider", prefs)
    end
  end

  defp default(body, _k, nil), do: body
  defp default(body, k, v), do: if(Map.has_key?(body, k), do: body, else: Map.put(body, k, v))

  defp system(body, _format, nil), do: body

  defp system(body, :oa_chat, sys) do
    msgs = if is_list(body["messages"]), do: body["messages"], else: []

    if Enum.any?(msgs, &(is_map(&1) and &1["role"] in ["system", "developer"])),
      do: body,
      else: Map.put(body, "messages", [%{"role" => "system", "content" => sys} | msgs])
  end

  defp system(body, :oa_resp, sys), do: default(body, "instructions", sys)
  defp system(body, :an_msg, sys), do: default(body, "system", sys)
  defp system(body, _format, _sys), do: body

  @doc """
  The guardrails a request runs: the preset's (never removable) plus the request body's `guardrails` list.
  shortcut: the list rides in the routing plan and the request telemetry; the §14 guardrail engine (#83) runs it.
  """
  @spec guardrails(used() | nil, map() | nil) :: [String.t()]
  def guardrails(used, body) do
    from_preset = (used && used.template["guardrails"]) || []

    from_request =
      case body do
        # untrusted: the same bound as a template's guardrails
        %{"guardrails" => l} when is_list(l) ->
          l |> Enum.filter(&(is_binary(&1) and byte_size(&1) in 1..128)) |> Enum.take(50)

        _ ->
          []
      end

    Enum.uniq(from_preset ++ from_request)
  end

  # --- helpers ----------------------------------------------------------------------------------------------------

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp changed(project_id) do
    org_id = with %{org_id: o} <- Tenancy.get_project(project_id), do: o
    Repo.after_commit(fn -> Snapshot.flush(:all, org_id) end)
  end

  defp env_changed(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)
end

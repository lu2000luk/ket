defmodule Ket.AI.Providers do
  @moduledoc """
  The provider registry (04 §4.1, §11, R-8): providers are data, owned by the org (every project of it) or by a
  project (`env_id` NULL = every environment, else one).

  Targets are the Op runner's `%{org_id, project_id, env_id}`: `project_id` nil = org scope (org providers only),
  set = project scope (the project's providers plus the inherited org ones). Under a project scope an org provider
  can only be disabled or re-enabled for the project (or for `env_id`); it is overridden by creating a project
  provider with the same slug.

  Effective set of an environment (`effective/1`): the project's providers with `env_id` NULL or that env, plus the
  org's providers whose slug no such project provider takes and that the project has not disabled (for the project
  or that env). `resolve_model/2` resolves `<slug>/<upstream_model>` in that set (project first, then org), then
  needs the model's direct access toggle (`ai_direct_models`, OD-57).

  apiKey (§11): write-only. A project provider's key is the project secret `ai_provider_<slug>_key` with one value
  per environment (or any project secret named with `api_key_secret`); an org provider's key is the org secret of
  the same name with one value. Reads show `has_key` and fingerprints, never the value.

  Changes broadcast `{:ai_providers_changed, org_id}` on `topic/0` after commit.

  `effective/1` reads the app DB and the secrets cache per call; the proxy reads `Ket.AI.Snapshot` instead, which
  every change here flushes (direct-model toggles too, as `{:ai_direct_models_changed, env_id}`).
  """
  import Ecto.Query

  alias Ket.{Error, Repo, Secrets, Tenancy}
  alias Ket.Scripts.Store

  alias Ket.AI.{
    Catalog,
    DirectModel,
    Presets,
    Probe,
    Provider,
    ProviderDisable,
    ProviderRow,
    Redacted,
    Snapshot
  }

  @topic "ket:ai_providers"
  @fields [:name, :base_url, :api_type, :headers, :auth, :settings]
  @project_only [:api_keys, :api_key_secret, :script_id]

  @type target :: %{
          required(:org_id) => String.t(),
          required(:project_id) => String.t() | nil,
          optional(:env_id) => String.t() | nil
        }
  @type entry :: %{
          row: ProviderRow.t(),
          owner: :org | :project,
          overridden_by: String.t() | nil,
          disabled_in: [String.t() | nil]
        }

  @doc "PubSub topic of `{:ai_providers_changed, org_id}`."
  def topic, do: @topic

  @doc "The secret name a provider's key is stored under (04 §11)."
  def key_secret_name(slug), do: "ai_provider_#{slug}_key"

  # --- reads ------------------------------------------------------------------------------------------------------

  @doc """
  The providers visible in `target`, project ones first per slug: org scope lists the org providers; project scope
  lists the project's (only those serving `env_id` when set) and the org ones annotated with `overridden_by` and
  `disabled_in` (env ids, nil = the whole project).
  """
  @spec list(target()) :: [entry()]
  def list(%{org_id: org_id} = t) do
    pid = t.project_id
    env_id = Map.get(t, :env_id)

    rows(org_id, pid)
    |> annotate(if(pid, do: disables(pid), else: []), env_id)
    |> Enum.sort_by(&sort_key/1)
  end

  @doc "The sort key of a listed entry (`slug owner`, unique among visible providers)."
  def sort_key(%{row: r, owner: owner}), do: "#{r.slug} #{if owner == :project, do: 0, else: 1}"

  @doc "One visible provider by `prv_` id (org scope: org providers; project scope: its own and the org's)."
  @spec get(target(), String.t()) :: {:ok, entry()} | {:error, Error.t()}
  def get(t, id) do
    case Enum.find(list(t), &(&1.row.id == id)) do
      nil -> {:error, Error.new(:not_found, "no provider #{inspect(id)} here")}
      e -> {:ok, e}
    end
  end

  @doc """
  The key metadata of `entries`: `%{secret_id => %{name, values: [%{env_id, version, fingerprint, kid, created_by,
  updated_at}]}}` (never a value).
  """
  @spec keys([entry()]) :: %{String.t() => map()}
  def keys(entries) do
    ids = entries |> Enum.map(& &1.row.api_key_secret_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    names = Secrets.names(ids)
    versions = Secrets.versions(ids)

    Map.new(names, fn {id, name} -> {id, %{name: name, values: Map.get(versions, id, [])}} end)
  end

  @doc "The shipped presets (`Ket.AI.Presets`)."
  def presets, do: Presets.all()

  # --- writes -----------------------------------------------------------------------------------------------------

  @doc """
  Creates a provider owned by the target (org scope: org-level; project scope: project-level, restricted to
  `env_id` when the target has one). `attrs`: `slug`, `name?`, `base_url`, `api_type`, `headers?`, `auth?`,
  `settings?`, `script_id?` (custom, project only), `preset?` (prefills; explicit attrs win), and the key:
  `api_key` (every environment the provider serves), `api_keys` (`%{env_id => key}`, project only) or
  `api_key_secret` (an existing project secret, project only).
  """
  @spec create(target(), map(), String.t()) :: {:ok, entry()} | {:error, term()}
  def create(t, attrs, created_by) do
    tx(fn ->
      with {:ok, attrs} <- with_preset(attrs),
           :ok <- scope_rules(t, attrs),
           {:ok, script_id} <- script(t, attrs[:script_id]),
           {:ok, row} <-
             %ProviderRow{
               org_id: t.org_id,
               project_id: t.project_id,
               env_id: t.project_id && Map.get(t, :env_id)
             }
             |> ProviderRow.changeset(
               attrs
               |> Map.take([:slug | @fields])
               |> Map.put_new(:name, attrs[:slug])
               |> Map.put(:script_id, script_id)
               |> normalize()
             )
             |> Repo.insert(),
           {:ok, row} <- store_key(row, attrs, nil, created_by) do
        changed(t.org_id)
        get(t, row.id)
      end
    end)
  end

  @doc """
  Updates a provider. Its owner's scope may change `name`, `base_url`, `api_type`, `headers`, `auth`, `settings`,
  `script_id`, `disabled`, and the key (`api_key` rotates the value of every environment it serves, or of the
  target's `env_id`; `api_keys`; `api_key_secret`; `remove_key: true` makes it keyless). Under a project scope an
  org provider takes only `disabled` (for the project, or the target's `env_id`). Returns the entry and the audit
  changes (`%{field => [old, new]}`, keys redacted).
  """
  @spec update(target(), String.t(), map(), String.t()) ::
          {:ok, entry(), map()} | {:error, term()}
  def update(t, id, attrs, created_by) do
    tx(fn ->
      with {:ok, %{row: row}} <- get(t, id), do: update_row(t, row, attrs, created_by)
    end)
    |> case do
      {:ok, {entry, changes}} -> {:ok, entry, changes}
      e -> e
    end
  end

  defp update_row(%{project_id: tp} = t, %{project_id: nil} = row, attrs, _by) when tp != nil,
    do: toggle_org(t, row, attrs)

  defp update_row(t, row, attrs, created_by), do: update_own(t, row, attrs, created_by)

  defp toggle_org(t, row, attrs) do
    case attrs do
      %{disabled: on?} when is_boolean(on?) and map_size(attrs) == 1 ->
        env_id = Map.get(t, :env_id)
        set_disable(t.project_id, row.id, env_id, attrs.disabled)
        changed(t.org_id)
        {:ok, e} = get(t, row.id)
        {:ok, {e, %{disabled: [not attrs.disabled, attrs.disabled], env_id: [nil, env_id]}}}

      _ ->
        {:error,
         Error.new(
           :invalid_input,
           "an org provider is changed at org scope; a project may only set disabled, or override it with a project provider of the same slug"
         )}
    end
  end

  defp set_disable(project_id, provider_id, env_id, true) do
    if disable_query(project_id, provider_id, env_id) |> Repo.one() == nil,
      do:
        Repo.insert!(%ProviderDisable{
          project_id: project_id,
          provider_id: provider_id,
          env_id: env_id,
          inserted_at: DateTime.utc_now()
        })
  end

  defp set_disable(project_id, provider_id, env_id, false),
    do: Repo.delete_all(disable_query(project_id, provider_id, env_id))

  defp disable_query(project_id, provider_id, env_id) do
    q =
      from(d in ProviderDisable,
        where: d.project_id == ^project_id and d.provider_id == ^provider_id
      )

    if env_id, do: where(q, [d], d.env_id == ^env_id), else: where(q, [d], is_nil(d.env_id))
  end

  defp update_own(t, row, attrs, created_by) do
    script_attr = Map.get(attrs, :script_id)

    with :ok <- scope_rules(t, attrs),
         {:ok, script_id} <- script(t, script_attr),
         fields =
           attrs
           |> Map.take(@fields)
           |> then(&if(script_attr, do: Map.put(&1, :script_id, script_id), else: &1))
           # leaving apiType custom drops the conversion script
           |> then(
             &if(&1[:api_type] && to_string(&1[:api_type]) != "custom",
               do: Map.put(&1, :script_id, nil),
               else: &1
             )
           )
           |> disabled(attrs, row)
           |> then(
             &if(attrs[:remove_key] == true, do: Map.put(&1, :api_key_secret_id, nil), else: &1)
           )
           |> normalize(),
         {:ok, updated} <- row |> ProviderRow.changeset(fields) |> Repo.update(),
         :ok <- if(attrs[:remove_key] == true, do: drop_key(row), else: :ok),
         {:ok, updated} <- store_key(updated, attrs, Map.get(t, :env_id), created_by) do
      changed(t.org_id)
      {:ok, e} = get(t, updated.id)
      {:ok, {e, changes(row, updated, attrs)}}
    end
  end

  defp disabled(fields, %{disabled: true}, %{disabled_at: nil}),
    do: Map.put(fields, :disabled_at, DateTime.utc_now())

  defp disabled(fields, %{disabled: false}, _row), do: Map.put(fields, :disabled_at, nil)
  defp disabled(fields, _attrs, _row), do: fields

  defp changes(old, new, attrs) do
    plain =
      for f <- [
            :name,
            :base_url,
            :api_type,
            :headers,
            :auth,
            :settings,
            :script_id,
            :api_key_secret_id
          ],
          Map.get(old, f) != Map.get(new, f),
          into: %{},
          do: {f, [Map.get(old, f), Map.get(new, f)]}

    plain =
      if old.disabled_at == nil != (new.disabled_at == nil),
        do: Map.put(plain, :disabled, [old.disabled_at != nil, new.disabled_at != nil]),
        else: plain

    if Enum.any?([:api_key, :api_keys], &Map.has_key?(attrs, &1)),
      do: Map.put(plain, :api_key, ["[redacted]", "[redacted]"]),
      else: plain
  end

  @doc """
  Soft-deletes a provider of the target's owner (an org provider only at org scope): drops its disables and direct
  model toggles, and erases the key secret Ket created for it (`ai_provider_<slug>_key`) when no other live provider
  uses it.
  """
  @spec delete(target(), String.t()) :: {:ok, entry()} | {:error, Error.t()}
  def delete(t, id) do
    tx(fn ->
      with {:ok, %{row: row} = e} <- get(t, id),
           :ok <- own(t, row) do
        now = DateTime.utc_now()
        Repo.update_all(from(r in ProviderRow, where: r.id == ^row.id), set: [deleted_at: now])
        Repo.delete_all(from(d in ProviderDisable, where: d.provider_id == ^row.id))
        Repo.delete_all(from(d in DirectModel, where: d.provider_id == ^row.id))
        :ok = drop_key(row)
        changed(t.org_id)
        {:ok, e}
      end
    end)
  end

  defp own(%{project_id: pid}, %{project_id: nil}) when is_binary(pid),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "an org provider is deleted at org scope; disable it for this project instead"
       )}

  defp own(_t, _row), do: :ok

  defp drop_key(%{api_key_secret_id: nil}), do: :ok

  defp drop_key(row) do
    sid = row.api_key_secret_id

    shared? =
      Repo.exists?(
        from(r in ProviderRow,
          where: r.api_key_secret_id == ^sid and r.id != ^row.id and is_nil(r.deleted_at)
        )
      )

    owned? = Map.get(Secrets.names([sid]), sid) == key_secret_name(row.slug)

    cond do
      shared? or not owned? -> :ok
      row.project_id -> ok(Secrets.delete(row.project_id, sid))
      true -> ok(Secrets.delete_org(row.org_id, sid))
    end
  end

  defp ok({:ok, _}), do: :ok
  defp ok({:error, %Error{code: :not_found}}), do: :ok

  # --- key storage --------------------------------------------------------------------------------------------------

  # `env_id`: the update's target env (rotate only there); nil = every environment the provider serves
  defp store_key(row, attrs, env_id, created_by) do
    cond do
      is_binary(attrs[:api_key_secret]) ->
        with {:ok, s} <- Secrets.get(row.project_id, attrs.api_key_secret),
             do: set_secret(row, s.id)

      is_binary(attrs[:api_key]) and row.project_id == nil ->
        with {:ok, s} <- org_secret(row, created_by),
             {:ok, _, _} <- Secrets.rotate_org(row.org_id, s.id, attrs.api_key, created_by),
             do: set_secret(row, s.id)

      is_binary(attrs[:api_key]) ->
        with {:ok, envs} <- serving(row, env_id),
             do: project_values(row, Map.new(envs, &{&1, attrs.api_key}), created_by)

      is_map(attrs[:api_keys]) and map_size(attrs.api_keys) > 0 ->
        with {:ok, envs} <- serving(row, nil),
             :ok <- served(Map.keys(attrs.api_keys), envs),
             do: project_values(row, attrs.api_keys, created_by)

      true ->
        {:ok, row}
    end
  end

  defp project_values(row, values, created_by) do
    with {:ok, s} <- project_secret(row, created_by),
         :ok <- Enum.reduce_while(values, :ok, &rotate_env(row, s.id, &1, &2, created_by)),
         do: set_secret(row, s.id)
  end

  defp rotate_env(row, secret_id, {env, key}, :ok, created_by) do
    case Secrets.rotate(row.project_id, secret_id, to_string(env), key, created_by) do
      {:ok, _, _} -> {:cont, :ok}
      e -> {:halt, e}
    end
  end

  # the provider's own key secret `ai_provider_<slug>_key` (created when missing). A reused secret
  # (api_key_secret) is never rotated here and a same-named secret is never adopted: both would let ai:admin
  # overwrite or pick up a secret it may not write or reveal.
  defp project_secret(%{api_key_secret_id: sid} = row, _by) when is_binary(sid) do
    with {:ok, s} <- Secrets.get(row.project_id, sid) do
      if s.name == key_secret_name(row.slug),
        do: {:ok, s},
        else:
          {:error,
           Error.new(
             :invalid_input,
             "this provider's key is the project secret #{s.name}: change it with secrets.set, or pass remove_key first"
           )}
    end
  end

  defp project_secret(row, by) do
    name = key_secret_name(row.slug)

    case Secrets.get(row.project_id, name) do
      {:ok, _} ->
        {:error, name_taken(name)}

      {:error, %Error{code: :not_found}} ->
        Secrets.create(row, %{name: name, description: "apiKey of AI provider #{row.slug}"}, by)
    end
  end

  defp name_taken(name),
    do:
      Error.new(
        :conflict,
        "a secret #{name} exists and is not this provider's: pass api_key_secret to use it, or delete it"
      )

  defp org_secret(%{api_key_secret_id: sid} = row, _by) when is_binary(sid),
    do: Secrets.get_org(row.org_id, sid)

  defp org_secret(row, by) do
    name = key_secret_name(row.slug)

    case Secrets.get_org(row.org_id, name) do
      {:ok, _} ->
        {:error, name_taken(name)}

      {:error, %Error{code: :not_found}} ->
        Secrets.create_org(
          row.org_id,
          %{name: name, description: "apiKey of AI provider #{row.slug}"},
          nil,
          by
        )
    end
  end

  defp set_secret(%{api_key_secret_id: id} = row, id), do: {:ok, row}

  defp set_secret(row, id),
    do: row |> Ecto.Changeset.change(api_key_secret_id: id) |> Repo.update()

  defp serving(%{env_id: restricted}, env_id) when is_binary(restricted) do
    if env_id in [nil, restricted],
      do: {:ok, [restricted]},
      else:
        {:error, Error.new(:invalid_input, "this provider serves only environment #{restricted}")}
  end

  defp serving(_row, env_id) when is_binary(env_id), do: {:ok, [env_id]}

  defp serving(row, nil) do
    case Tenancy.list_environments(row.project_id) do
      [] -> {:error, Error.new(:invalid_input, "the project has no environment to set a key in")}
      envs -> {:ok, Enum.map(envs, & &1.id)}
    end
  end

  defp served(keys, envs) do
    case Enum.map(keys, &to_string/1) -- envs do
      [] ->
        :ok

      bad ->
        {:error,
         Error.new(:invalid_input, "api_keys names environments this provider does not serve", %{
           env_ids: bad
         })}
    end
  end

  # --- validation -------------------------------------------------------------------------------------------------

  defp with_preset(%{preset: id} = attrs) when is_binary(id) do
    case Presets.get(id) do
      {:ok, p} ->
        defaults =
          %{
            name: p["name"],
            base_url: p["base_url"],
            api_type: p["api_type"],
            headers: p["headers"],
            auth: p["auth"]
          }
          |> Map.reject(fn {_, v} -> is_nil(v) end)

        settings = Map.merge(p["settings"] || %{}, stringify(attrs[:settings] || %{}))

        {:ok,
         defaults
         |> Map.merge(Map.delete(attrs, :preset))
         |> Map.put(:settings, settings)}

      :error ->
        {:error,
         Error.new(
           :invalid_input,
           "unknown preset #{inspect(id)} (ai_providers.presets lists them)"
         )}
    end
  end

  defp with_preset(attrs), do: {:ok, Map.delete(attrs, :preset)}

  defp scope_rules(t, attrs) do
    cond do
      t.project_id == nil and Enum.any?(@project_only, &Map.has_key?(attrs, &1)) ->
        {:error,
         Error.new(
           :invalid_input,
           "api_keys, api_key_secret and script_id are for project providers (an org key is one value: api_key)"
         )}

      Enum.count([:api_key, :api_keys, :api_key_secret, :remove_key], &Map.has_key?(attrs, &1)) >
          1 ->
        {:error,
         Error.new(:invalid_input, "pass one of api_key, api_keys, api_key_secret, remove_key")}

      # the key goes into an HTTP header: a pasted newline would only fail later as an opaque error
      not Enum.all?(keys_given(attrs), &(is_binary(&1) and not String.match?(&1, ~r/[ -]/))) ->
        {:error,
         Error.new(:invalid_input, "an apiKey has no control characters (a pasted line break?)")}

      true ->
        :ok
    end
  end

  defp keys_given(attrs) do
    Enum.reject([attrs[:api_key]], &is_nil/1) ++
      if(is_map(attrs[:api_keys]), do: Map.values(attrs.api_keys), else: [])
  end

  defp script(_t, nil), do: {:ok, nil}

  defp script(%{project_id: pid}, ref) when is_binary(pid) do
    case Store.get_script(pid, ref) do
      {:ok, %{runtime: :js, id: id}} -> {:ok, id}
      {:ok, _} -> {:error, Error.new(:invalid_input, "a conversion script is a js script")}
      e -> e
    end
  end

  defp script(_t, _ref), do: {:error, Error.new(:invalid_input, "an org provider has no script")}

  defp normalize(fields) do
    fields
    |> then(
      &if(is_map(&1[:settings]),
        do: Map.update!(&1, :settings, fn s -> stringify(s) end),
        else: &1
      )
    )
    |> then(
      &if(is_map(&1[:headers]), do: Map.update!(&1, :headers, fn h -> stringify(h) end), else: &1)
    )
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  # Snapshot.flush/2 drops this node's hot-path entries and broadcasts `{:ai_providers_changed, org_id}`
  defp changed(org_id), do: Repo.after_commit(fn -> Snapshot.flush(:all, org_id) end)

  # --- effective set and resolution -------------------------------------------------------------------------------

  defp rows(org_id, project_id) do
    q = from(r in ProviderRow, where: r.org_id == ^org_id and is_nil(r.deleted_at))

    q =
      if project_id,
        do: where(q, [r], is_nil(r.project_id) or r.project_id == ^project_id),
        else: where(q, [r], is_nil(r.project_id))

    Repo.all(q)
  end

  defp disables(project_id),
    do: Repo.all(from(d in ProviderDisable, where: d.project_id == ^project_id))

  defp annotate(rows, disables, env_id) do
    {own, org} = Enum.split_with(rows, & &1.project_id)
    own = if env_id, do: Enum.filter(own, &(&1.env_id in [nil, env_id])), else: own
    by_slug = Map.new(own, &{&1.slug, &1.id})

    Enum.map(own, &entry(&1, :project)) ++
      Enum.map(org, fn r ->
        %{
          entry(r, :org)
          | overridden_by: Map.get(by_slug, r.slug),
            disabled_in:
              for(
                d <- disables,
                d.provider_id == r.id and (env_id == nil or d.env_id in [nil, env_id]),
                do: d.env_id
              )
        }
      end)
  end

  defp entry(row, owner), do: %{row: row, owner: owner, overridden_by: nil, disabled_in: []}

  # the entries an environment resolves: not overridden, not disabled for it
  defp visible(env_id) do
    with %{project_id: pid} <- Tenancy.get_environment(env_id),
         %{org_id: org_id} <- Tenancy.get_project(pid) do
      list(%{org_id: org_id, project_id: pid, env_id: env_id})
      |> Enum.filter(&(&1.overridden_by == nil and &1.disabled_in == []))
    else
      _ -> []
    end
  end

  @doc """
  The providers environment `env_id` can use, compiled with that environment's key (`Ket.AI.Provider`); a disabled
  one or one without a key value there has `usable: false`.
  """
  @spec effective(String.t()) :: [Provider.t()]
  def effective(env_id) do
    entries = visible(env_id)

    names =
      entries |> Enum.map(& &1.row.api_key_secret_id) |> Enum.reject(&is_nil/1) |> Secrets.names()

    Enum.map(entries, &compile(&1, env_id, names))
  end

  @doc "The provider with `slug` in `env_id`'s effective set (project first, then org)."
  @spec lookup(String.t(), String.t()) :: {:ok, Provider.t()} | {:error, Error.t()}
  def lookup(env_id, slug) do
    # find the slug first: only the match's key is decrypted
    case Enum.find(visible(env_id), &(&1.row.slug == slug)) do
      nil ->
        {:error, Error.new(:unknown_model, "no provider #{inspect(slug)} in this environment")}

      e ->
        {:ok,
         compile(e, env_id, Secrets.names(Enum.reject([e.row.api_key_secret_id], &is_nil/1)))}
    end
  end

  @doc """
  Resolves a direct model name `<slug>/<upstream_model>` in `env_id` (04 §2.2): `unknown_model` (404) when no
  provider has the slug here, `model_not_allowed` (403) when direct access to that model is off, `no_healthy_target`
  (503) when the provider cannot serve this environment. Returns the provider, the upstream model and its
  `on_client_abort`.
  """
  @spec resolve_model(String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def resolve_model(env_id, model) when is_binary(model) do
    with [slug, upstream] when upstream != "" <- String.split(model, "/", parts: 2),
         {:ok, p} <- lookup(env_id, slug) do
      abort = direct_abort(env_id, p, upstream)

      cond do
        abort == nil ->
          {:error,
           Error.new(
             :model_not_allowed,
             "direct access to #{model} is off in this environment (ai_direct_models.set)"
           )}

        not p.usable ->
          {:error,
           Error.new(
             :no_healthy_target,
             "provider #{slug} cannot serve this environment: #{p.unusable_reason}"
           )}

        true ->
          {:ok, %{provider: p, upstream_model: upstream, on_client_abort: abort}}
      end
    else
      {:error, _} = e ->
        e

      _ ->
        {:error, Error.new(:unknown_model, "#{inspect(model)} is not a <provider>/<model> name")}
    end
  end

  # the stored abort policy when direct access is on (an explicit choice, else the default for catalog models), nil off
  defp direct_abort(env_id, p, upstream) do
    case Repo.get_by(DirectModel, env_id: env_id, provider_id: p.id, upstream_model: upstream) do
      %DirectModel{enabled: true, on_client_abort: abort} -> abort
      %DirectModel{} -> nil
      nil -> if default_direct?(env_id, p, upstream), do: :cancel
    end
  end

  @doc """
  Whether a model without an explicit choice has direct access in `env_id`: the project/env default is on and the
  model is in the catalog of provider `p` (OD-57, 04 §2.2).
  """
  @spec default_direct?(String.t(), Provider.t(), String.t()) :: boolean()
  def default_direct?(env_id, p, upstream) do
    snap = Snapshot.get(env_id)

    Map.get(snap, :direct_default, false) and
      Catalog.entry(p, upstream, Map.get(snap, :overrides, %{})) != nil
  end

  defp compile(%{row: r, owner: owner}, env_id, names) do
    p = %Provider{
      id: r.id,
      org_id: r.org_id,
      project_id: r.project_id,
      env_id: r.env_id,
      owner: owner,
      slug: r.slug,
      name: r.name,
      base_url: r.base_url,
      api_type: r.api_type,
      script_id: r.script_id,
      headers: r.headers || %{},
      auth: r.auth,
      settings: r.settings || %{},
      param_corrections: r.param_corrections || %{}
    }

    cond do
      r.disabled_at -> %{p | usable: false, unusable_reason: "disabled"}
      r.api_key_secret_id == nil -> p
      true -> with_key(p, r, env_id, Map.get(names, r.api_key_secret_id))
    end
  end

  defp with_key(p, _r, _env_id, nil),
    do: %{p | usable: false, unusable_reason: "its key secret was deleted"}

  defp with_key(p, r, env_id, name) do
    value =
      cond do
        r.project_id == nil -> Secrets.org_value(r.org_id, name)
        env_id -> Secrets.value(r.project_id, env_id, name)
        true -> {:error, :no_env}
      end

    case value do
      {:ok, key} ->
        %{p | api_key: Redacted.wrap(key), key_fingerprint: Ket.Vault.fingerprint(key)}

      _ ->
        %{p | usable: false, unusable_reason: "no apiKey value in this environment"}
    end
  end

  # --- test -------------------------------------------------------------------------------------------------------

  @doc """
  The test button (Op `ai_providers.test`, 04 §11): one cheap authenticated GET (`Ket.AI.Provider.probe_path/1`)
  with the key of the target's environment (a project provider's key is per environment, so its test needs one).
  Returns `%{ok, status, latency_ms, error}`; never a body or header.
  """
  @spec test(target(), String.t(), pos_integer()) :: {:ok, map()} | {:error, Error.t()}
  def test(t, id, timeout_ms) do
    env_id = Map.get(t, :env_id)

    with {:ok, %{row: r} = e} <- get(t, id),
         :ok <- test_env(r, env_id) do
      names = Secrets.names(Enum.reject([r.api_key_secret_id], &is_nil/1))
      p = compile(e, env_id || r.env_id, names)

      if p.unusable_reason in [nil, "disabled"],
        do: {:ok, Probe.run(p, timeout_ms)},
        else: {:ok, %{ok: false, status: nil, latency_ms: 0, error: "no_key"}}
    end
  end

  defp test_env(%{project_id: pid, api_key_secret_id: sid, env_id: nil}, nil)
       when is_binary(pid) and is_binary(sid),
       do:
         {:error,
          Error.new(:invalid_input, "pass env_id: a project provider's key is per environment")}

  defp test_env(_row, _env_id), do: :ok

  # --- direct access choice (OD-57) --------------------------------------------------------------------------------

  @doc "A page of `env_id`'s direct models (optionally of one provider), by provider then model."
  @spec list_direct(String.t(), String.t() | nil, keyword()) ::
          {:ok, {[DirectModel.t()], String.t() | nil}} | {:error, Error.t()}
  def list_direct(env_id, provider_id, opts) do
    if provider_id && Ket.ID.decode(provider_id, "prv") == :error do
      {:error, Error.new(:invalid_input, "provider_id is a prv_ id")}
    else
      q = from(d in DirectModel, where: d.env_id == ^env_id)
      q = if provider_id, do: where(q, [d], d.provider_id == ^provider_id), else: q
      Repo.Page.query(q, [asc: :provider_id, asc: :upstream_model], opts[:limit], opts[:after])
    end
  end

  @doc """
  Sets the explicit direct-access choice for `<provider slug>/<upstream_model>` in `env_id`: `true` on, `false`
  off (an upsert, keeping `on_client_abort` unless given), `nil` removes the choice so the model follows the
  project/env default. The provider must be in the environment's effective set. Returns
  `{row_or_nil, previous_or_nil}`.
  """
  @spec set_direct(
          String.t(),
          String.t(),
          String.t(),
          boolean() | nil,
          Ket.AI.AbortPolicy.t() | nil
        ) ::
          {:ok, {DirectModel.t() | nil, DirectModel.t() | nil}} | {:error, Error.t()}
  def set_direct(env_id, provider_id, model, enabled, on_client_abort) do
    with :ok <- valid_model(model),
         true <- Enum.any?(visible(env_id), &(&1.row.id == provider_id)) || :not_visible do
      prev =
        Repo.get_by(DirectModel, env_id: env_id, provider_id: provider_id, upstream_model: model)

      if enabled == nil,
        do: reset_direct(env_id, prev),
        else: put_direct({env_id, provider_id, model}, enabled, on_client_abort, prev)
    else
      :not_visible ->
        {:error, Error.new(:not_found, "no provider #{inspect(provider_id)} in this environment")}

      e ->
        e
    end
  end

  defp put_direct({env_id, provider_id, model}, enabled, on_client_abort, prev) do
    row = %DirectModel{
      env_id: env_id,
      provider_id: provider_id,
      upstream_model: model,
      enabled: enabled,
      on_client_abort: on_client_abort || (prev && prev.on_client_abort) || :cancel,
      updated_at: DateTime.utc_now()
    }

    Repo.insert!(row,
      on_conflict: {:replace, [:enabled, :on_client_abort, :updated_at]},
      conflict_target: [:env_id, :provider_id, :upstream_model]
    )

    direct_changed(env_id)
    {:ok, {row, prev}}
  end

  defp reset_direct(_env_id, nil), do: {:ok, {nil, nil}}

  defp reset_direct(env_id, prev) do
    Repo.delete!(prev)
    direct_changed(env_id)
    {:ok, {nil, prev}}
  end

  defp direct_changed(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)

  defp valid_model(m) when is_binary(m) and byte_size(m) in 1..256 do
    if String.valid?(m) and not String.match?(m, ~r/[\x00-\x1f\x7f]/),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "upstream_model is printable text")}
  end

  defp valid_model(_), do: {:error, Error.new(:invalid_input, "upstream_model is 1 to 256 bytes")}
end

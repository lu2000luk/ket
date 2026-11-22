defmodule Ket.ConfigVars do
  @moduledoc """
  Config vars (03 §11): a typed key per project (`string`, `number`, `boolean`, `json`) with an optional default
  and one value per environment. Scripts see `ctx.config` = the defaults overlaid by the environment's values
  (`snapshot/1`: `%{v, vars, models, clients}`, delivered by reference, 03 §4.3, and by the bridge op `config.get`).

  Keys: `[A-Za-z_][A-Za-z0-9_]{0,63}`, verbatim (no case folding), unique per project among live vars; a deleted
  var's key can be reused. Values: a JSON value of the var's type, at most 16 KiB encoded; one environment's whole
  config at most 64 KiB (it travels in the invoke body). A var with neither a default nor a value is `null`.

  Every change bumps `environments.config_version` of the environments it touches (a var's definition: every
  environment of the project; a value: that one) in the caller's transaction, and after commit drops the cached
  snapshots on every node (PubSub `ket:config_vars`). `v` of a snapshot is that `config_version`.

  As built (Milestone B): `models` is `[]` until AI aliases exist (04 §18); `clients` lists the project's client
  slugs.
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Repo, Ket.Tenancy],
    exports: [Cache, Var, Value]

  import Ecto.Query

  alias Ket.ConfigVars.{Cache, Value, Var}
  alias Ket.{Error, Repo, Tenancy}

  @topic "ket:config_vars"
  @max_value 16_384
  @max_env 65_536
  @max_vars 500

  @type project :: %{org_id: String.t(), project_id: String.t()}

  @doc "The PubSub topic of change messages `{:config_changed, [env_id]}`."
  def topic, do: @topic

  @doc """
  Creates a config var of `project`. `attrs`: `key`, `type`, `description?`, `default?` (a value of the type),
  `values?` (`%{env_id => value}`, environments of the project). `by` is recorded on each value.
  """
  @spec create(project(), map(), String.t()) :: {:ok, Var.t()} | {:error, term()}
  def create(%{project_id: project_id}, attrs, by) do
    attrs = stringify(attrs)
    values = attrs["values"] || %{}

    tx(fn ->
      with :ok <- room(project_id),
           {:ok, type} <- type(attrs["type"]),
           {:ok, default} <- default(type, attrs),
           {:ok, var} <-
             %Var{project_id: project_id}
             |> Var.changeset(%{
               key: attrs["key"],
               type: type,
               description: attrs["description"],
               default_value: default
             })
             |> Repo.insert(),
           :ok <- put_values(var, values, by),
           :ok <- fits(project_id) do
        changed(project_id, :all)
        {:ok, var}
      end
    end)
  end

  @doc "A live config var of the project by key or `cfg_` id."
  @spec get(String.t(), String.t()) :: {:ok, Var.t()} | {:error, Error.t()}
  def get(project_id, ref) when is_binary(ref) do
    q = from(v in Var, where: v.project_id == ^project_id and is_nil(v.deleted_at))

    q =
      case Ket.ID.decode(ref, "cfg") do
        {:ok, _} -> where(q, [v], v.id == ^ref)
        :error -> where(q, [v], v.key == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no config var #{inspect(ref)} in this project")}
      v -> {:ok, v}
    end
  end

  def get(_project_id, _ref), do: {:error, Error.new(:invalid_input, "key must be a string")}

  @doc "A page of the project's live config vars, by key (`Ket.Repo.Page`)."
  @spec page(String.t(), keyword()) :: {:ok, {[Var.t()], String.t() | nil}} | {:error, Error.t()}
  def page(project_id, opts) do
    q = from(v in Var, where: v.project_id == ^project_id and is_nil(v.deleted_at))
    Repo.Page.query(q, [asc: :key, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The ids among `ids` of the vars with a value stored in `env_id` (ids only, no values read)."
  @spec set_in([String.t()], String.t()) :: MapSet.t(String.t())
  def set_in([], _env_id), do: MapSet.new()

  def set_in(ids, env_id) do
    from(x in Value,
      where: x.config_var_id in ^ids and x.env_id == ^env_id,
      select: x.config_var_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  @doc "The values of the vars with `ids`: `%{var_id => [%{env_id, value, updated_by, updated_at}]}`."
  @spec values([String.t()]) :: %{String.t() => [map()]}
  def values([]), do: %{}

  def values(ids) do
    from(x in Value, where: x.config_var_id in ^ids, order_by: [asc: x.env_id])
    |> Repo.all()
    |> Enum.group_by(& &1.config_var_id, fn x ->
      %{
        env_id: x.env_id,
        value: unwrap(x.value),
        updated_by: x.updated_by,
        updated_at: x.updated_at
      }
    end)
  end

  @doc """
  Updates a var: `description`, `key` (a rename: scripts reading the old key see nothing), `default` (`nil` clears
  it), `type` (every stored value and the default must already be of the new type). Returns the var and the audit
  changes.
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, Var.t(), map()} | {:error, term()}
  def update(project_id, ref, attrs) do
    attrs = stringify(attrs)

    tx(fn ->
      with {:ok, var} <- get(project_id, ref),
           {:ok, type} <- type(Map.get(attrs, "type", Atom.to_string(var.type))),
           {:ok, default} <- new_default(type, attrs, var),
           :ok <- retype_values(var, type),
           {:ok, new} <-
             var
             |> Var.changeset(%{
               key: Map.get(attrs, "key", var.key),
               type: type,
               description: Map.get(attrs, "description", var.description),
               default_value: default
             })
             |> Repo.update(),
           :ok <- fits(project_id) do
        changed(project_id, :all)

        {:ok, {new, changes(var, new)}}
      end
    end)
    |> case do
      {:ok, {var, changes}} -> {:ok, var, changes}
      e -> e
    end
  end

  @doc "Soft-deletes the var and erases its values in every environment; the key can be created again."
  @spec delete(String.t(), String.t()) :: {:ok, Var.t()} | {:error, Error.t()}
  def delete(project_id, ref) do
    tx(fn ->
      with {:ok, var} <- get(project_id, ref) do
        Repo.delete_all(from(x in Value, where: x.config_var_id == ^var.id))
        now = DateTime.utc_now()

        {1, _} =
          Repo.update_all(from(v in Var, where: v.id == ^var.id), set: [deleted_at: now])

        changed(project_id, :all)
        {:ok, %{var | deleted_at: now}}
      end
    end)
  end

  @doc "Sets the var's value in `env_id` (of the var's project). Returns the var and `%{env_id, old, new}`."
  @spec set_value(String.t(), String.t(), String.t(), term(), String.t()) ::
          {:ok, Var.t(), map()} | {:error, Error.t()}
  def set_value(project_id, ref, env_id, value, by) do
    tx(fn ->
      with {:ok, var} <- get(project_id, ref),
           {:ok, env_id} <- env_of(project_id, env_id),
           old = current(var.id, env_id),
           :ok <- put_value(var, env_id, value, by),
           :ok <- fits(project_id, [env_id]) do
        changed(project_id, [env_id])
        {:ok, {var, %{env_id: env_id, old: old, new: value}}}
      end
    end)
    |> case do
      {:ok, {var, info}} -> {:ok, var, info}
      e -> e
    end
  end

  @doc "Removes the var's value in `env_id`, so the environment sees the default again. Returns the old value."
  @spec unset_value(String.t(), String.t(), String.t()) ::
          {:ok, Var.t(), term()} | {:error, Error.t()}
  def unset_value(project_id, ref, env_id) do
    tx(fn ->
      with {:ok, var} <- get(project_id, ref),
           {:ok, env_id} <- env_of(project_id, env_id) do
        old = current(var.id, env_id)

        Repo.delete_all(
          from(x in Value, where: x.config_var_id == ^var.id and x.env_id == ^env_id)
        )

        changed(project_id, [env_id])
        {:ok, {var, old}}
      end
    end)
    |> case do
      {:ok, {var, old}} -> {:ok, var, old}
      e -> e
    end
  end

  @doc """
  What scripts of `env_id` see as `ctx.config` (03 §4.1 `config` full form): `%{v, vars, models, clients}`, cached
  per node (`Ket.ConfigVars.Cache`). An unknown environment has `v: 0` and no vars.
  """
  @spec snapshot(String.t()) :: map()
  def snapshot(env_id) do
    case Cache.fetch(env_id) do
      {:ok, snap} ->
        snap

      :miss ->
        snap = load(env_id)
        Cache.put(env_id, snap)
        snap
    end
  end

  @doc "`snapshot/1` read from the app DB, bypassing the cache."
  @spec load(String.t()) :: map()
  def load(env_id) do
    # config_version first: a change committing in between pairs an older v with newer vars, never the reverse
    case Tenancy.get_environment(env_id) do
      nil ->
        %{v: 0, vars: %{}, models: [], clients: []}

      env ->
        %{
          v: env.config_version,
          vars: resolve(env.project_id, env.id),
          models: [],
          clients: env.project_id |> Tenancy.list_clients() |> Enum.map(& &1.slug)
        }
    end
  end

  # defaults overlaid by the env's values
  defp resolve(project_id, env_id) do
    from(v in Var,
      left_join: x in Value,
      on: x.config_var_id == v.id and x.env_id == ^env_id,
      where: v.project_id == ^project_id and is_nil(v.deleted_at),
      select: {v.key, x.value, v.default_value}
    )
    |> Repo.all()
    |> Map.new(fn {k, value, default} -> {k, unwrap(value || default)} end)
  end

  @doc "Checks `value` against `type` (`:string | :number | :boolean | :json`) and the 16 KiB limit."
  @spec validate(atom(), term()) :: :ok | {:error, Error.t()}
  def validate(type, value) do
    cond do
      not of_type?(type, value) ->
        {:error, Error.new(:invalid_input, "the value must be a #{type}", %{type: type})}

      byte_size(Jason.encode!(value)) > @max_value ->
        {:error,
         Error.new(:invalid_input, "a config value is at most #{@max_value} bytes of JSON")}

      true ->
        :ok
    end
  end

  defp of_type?(:string, v), do: is_binary(v)
  defp of_type?(:number, v), do: is_number(v)
  defp of_type?(:boolean, v), do: is_boolean(v)
  defp of_type?(:json, v), do: not is_nil(v) and json?(v)

  defp json?(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: true
  defp json?(l) when is_list(l), do: Enum.all?(l, &json?/1)
  defp json?(m) when is_map(m), do: Enum.all?(m, fn {k, v} -> is_binary(k) and json?(v) end)
  defp json?(_), do: false

  # --- internals ---------------------------------------------------------------------------------------------

  defp type(t) when t in ~w(string number boolean json), do: {:ok, String.to_existing_atom(t)}
  defp type(t) when t in [:string, :number, :boolean, :json], do: {:ok, t}

  defp type(_),
    do: {:error, Error.new(:invalid_input, "type must be string, number, boolean or json")}

  defp default(type, attrs) do
    case attrs["default"] do
      nil -> {:ok, nil}
      v -> with :ok <- validate(type, v), do: {:ok, wrap(v)}
    end
  end

  defp new_default(type, attrs, var) do
    if Map.has_key?(attrs, "default"),
      do: default(type, attrs),
      else: retype(type, var.default_value)
  end

  defp changes(old, new) do
    d = diff(old, new, [:key, :type, :description])

    if old.default_value == new.default_value,
      do: d,
      else: Map.put(d, :default, [unwrap(old.default_value), unwrap(new.default_value)])
  end

  defp retype(_type, nil), do: {:ok, nil}

  defp retype(type, %{"v" => v} = d) do
    if of_type?(type, v),
      do: {:ok, d},
      else:
        {:error, Error.new(:invalid_input, "the default is not a #{type}; pass a new default")}
  end

  defp retype_values(var, type) do
    bad =
      from(x in Value, where: x.config_var_id == ^var.id, select: {x.env_id, x.value})
      |> Repo.all()
      |> Enum.reject(fn {_, value} -> of_type?(type, unwrap(value)) end)
      |> Enum.map(&elem(&1, 0))

    if bad == [],
      do: :ok,
      else:
        {:error,
         Error.new(:invalid_input, "values in #{length(bad)} environment(s) are not a #{type}", %{
           env_ids: bad
         })}
  end

  defp put_values(var, values, by) when is_map(values) do
    Enum.reduce_while(values, :ok, fn {env_id, v}, :ok ->
      case put_value(var, env_id, v, by) do
        :ok -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp put_values(_var, _values, _by),
    do: {:error, Error.new(:invalid_input, "values must map env ids to values")}

  defp put_value(%Var{} = var, env_id, value, by) do
    with :ok <- validate(var.type, value),
         {:ok, env_id} <- env_of(var.project_id, env_id) do
      Repo.insert!(
        %Value{
          config_var_id: var.id,
          env_id: env_id,
          value: wrap(value),
          updated_by: by,
          updated_at: DateTime.utc_now()
        },
        on_conflict: {:replace, [:value, :updated_by, :updated_at]},
        conflict_target: [:config_var_id, :env_id]
      )

      :ok
    end
  end

  defp current(var_id, env_id) do
    from(x in Value, where: x.config_var_id == ^var_id and x.env_id == ^env_id, select: x.value)
    |> Repo.one()
    |> unwrap()
  end

  defp env_id(env_id) do
    case Ket.ID.decode(env_id, "env") do
      {:ok, _} -> {:ok, env_id}
      :error -> {:error, Error.new(:invalid_input, "env_id must be an env_ id")}
    end
  end

  defp env_of(project_id, env_id) when is_binary(env_id) do
    with {:ok, _} <- env_id(env_id) do
      case Tenancy.get_environment(env_id) do
        %{project_id: ^project_id, id: id} -> {:ok, id}
        _ -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)} in this project")}
      end
    end
  end

  defp env_of(_project_id, _env_id),
    do: {:error, Error.new(:invalid_input, "env_id must be an env_ id")}

  defp room(project_id) do
    n =
      Repo.one(
        from(v in Var,
          where: v.project_id == ^project_id and is_nil(v.deleted_at),
          select: count()
        )
      )

    if n < @max_vars,
      do: :ok,
      else: {:error, Error.new(:conflict, "a project has at most #{@max_vars} config vars")}
  end

  # one environment's whole config travels in the invoke body (≤ 256 KiB): keep it well under
  defp fits(project_id, env_ids \\ nil) do
    env_ids = env_ids || Enum.map(Tenancy.list_environments(project_id), & &1.id)

    case Enum.find(env_ids, &(byte_size(Jason.encode!(resolve(project_id, &1))) > @max_env)) do
      nil ->
        :ok

      env_id ->
        {:error,
         Error.new(:invalid_input, "the config of #{env_id} would be over #{@max_env} bytes", %{
           env_id: env_id
         })}
    end
  end

  defp changed(project_id, envs) do
    env_ids =
      if envs == :all,
        do: Enum.map(Tenancy.list_environments(project_id), & &1.id),
        else: envs

    Enum.each(env_ids, &Tenancy.bump_config_version/1)

    Repo.after_commit(fn ->
      Cache.drop(env_ids)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:config_changed, env_ids})
    end)
  end

  defp diff(old, new, fields) do
    for f <- fields,
        Map.get(old, f) != Map.get(new, f),
        into: %{},
        do: {f, [Map.get(old, f), Map.get(new, f)]}
  end

  defp wrap(v), do: %{"v" => v}
  defp unwrap(%{"v" => v}), do: v
  defp unwrap(nil), do: nil

  defp stringify(attrs), do: Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))
end

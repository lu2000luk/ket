defmodule Ket.UiKit do
  @moduledoc """
  UI Kit core (19, R-38, roadmap #373): custom end-user UIs (surveys and their input kits, the consent banner, the
  feedback widget, the crash dialog, in-app layouts, shared components and React emails) stored in the project's
  git repo, versioned per item tree and run per env by its deployed commit.

  - `Ket.UiKit.Item` (`uik_`), `Ket.UiKit.Version` (`uiv_`), `Ket.UiKit.EnvVersion`, `Ket.UiKit.Binding`.
  - `Ket.UiKit.Source`: items in commits, versions, and the `Ket.Scripts.GitDeploy` plug-ins (push validation on
    every branch, the protected-env deploy gate, env versions moved by deploys).
  - `Ket.UiKit.Manifest`: the validation of one item (19 §4.1, §6.2).
  - This module: item reads, env versions and bindings (19 §11.1) for the `ui_kit.*` Ops.

  - `Ket.UiKit.Compile` (#374): the server compiler (esbuild, Tailwind via `Ket.UiKit.Tailwind`, tsc, shared runtime
    chunks, content-hashed files with SRI, kind contracts, budgets, cache and concurrency) against the vendored
    allow-list of `Ket.UiKit.Vendor` (and the packages an instance admin vendors).

  - `Ket.UiKit.Delivery` (#375): descriptors for `include: ["ui"]`, the `/u/v1/` files and preview links (`uip_`).

  - `Ket.UiKit.Props` (#377): script-driven props (`ui.props:<item path>`, 19 §8) for `POST /f/v1/ui/props` and
    the `ui_kit.props` Op.

  Kits and the dashboard area are #376–#380.
  """
  use Boundary,
    deps: [
      Ket.Authz,
      Ket.Error,
      Ket.Experiments,
      Ket.Feedback,
      Ket.Flags,
      Ket.Git,
      Ket.ID,
      Ket.Repo,
      Ket.Scripts,
      Ket.Storage,
      Ket.Tenancy,
      Ket.Types.JSON
    ],
    exports: [
      Binding,
      Compile,
      Delivery,
      EnvVersion,
      Item,
      Manifest,
      PreviewLink,
      Props,
      Source,
      Tailwind,
      Vendor,
      VendorPackage,
      Version
    ]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Feedback.Surveys
  alias Ket.Flags.{Flag, Store}
  alias Ket.UiKit.{Binding, Compile, Delivery, EnvVersion, Item, Version}

  @slot_kinds %{
    "consent_banner" => "consent_banner",
    "feedback_widget" => "feedback_widget",
    "crash_dialog" => "crash_dialog",
    "survey" => "survey",
    "survey_kit" => "survey_kit",
    "in_app" => "in_app"
  }
  @targeted ~w(survey survey_kit in_app)
  @variant ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @message_key ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/

  @doc """
  Per-node children: the compile slots (`KET_UI_COMPILE_CONCURRENCY`), the npm client of vendor_add and the file-set
  cache of `/u/v1/`.
  """
  def child_specs,
    do:
      Compile.child_specs() ++
        [
          {Finch, name: Ket.UiKit.Finch, pools: %{default: [size: 4, count: 1]}},
          Ket.UiKit.Delivery
        ]

  @doc "The slot bases (`consent_banner`, …); `survey`, `survey_kit` and `in_app` also take `:<target>`."
  def slots, do: @slot_kinds |> Map.keys() |> Enum.sort()

  # --- items -------------------------------------------------------------------------------------------------

  @doc "Item `ref` (`uik_` id or repo path) of project `pid`."
  @spec get(String.t(), String.t()) :: {:ok, Item.t()} | {:error, Error.t()}
  def get(pid, ref) do
    found =
      case Ket.ID.decode(ref, "uik") do
        {:ok, _} -> Repo.get_by(Item, id: ref, project_id: pid)
        _ -> Repo.get_by(Item, path: String.trim(ref, "/"), project_id: pid)
      end

    if found, do: {:ok, found}, else: {:error, Error.new(:not_found, "UI item not found")}
  end

  @doc "A page of project `pid`'s items by path (`opts`: `kind`, `q`, `limit`, `after`)."
  def page(pid, opts) do
    q = from(i in Item, where: i.project_id == ^pid)
    q = if k = opts[:kind], do: from(i in q, where: i.kind == ^k), else: q

    q
    |> Repo.Page.search([:path, :title], opts[:q])
    |> Repo.Page.query([asc: :path, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The items of `ids`."
  def items(ids), do: Repo.all(from(i in Item, where: i.id in ^ids))

  @doc "Per item id: the env versions `[{env_version, version}]` of `item_ids`."
  def env_versions(item_ids) do
    from(e in EnvVersion,
      join: v in Version,
      on: v.id == e.version_id,
      where: e.item_id in ^item_ids,
      select: {e, v}
    )
    |> Repo.all()
    |> Enum.group_by(fn {e, _} -> e.item_id end)
  end

  @doc "Per item id: its bindings in every env."
  def item_bindings(item_ids),
    do:
      from(b in Binding, where: b.item_id in ^item_ids, order_by: [asc: b.env_id, asc: b.slot])
      |> Repo.all()
      |> Enum.group_by(& &1.item_id)

  @doc "The newest versions of `item_id` (at most `limit`)."
  def versions(item_id, limit \\ 20),
    do:
      Repo.all(
        from(v in Version,
          where: v.item_id == ^item_id,
          order_by: [desc: v.inserted_at, desc: v.id],
          limit: ^limit
        )
      )

  @doc "Version `id` of project `pid`."
  @spec version(String.t(), String.t()) :: {:ok, Version.t()} | {:error, Error.t()}
  def version(pid, id) do
    found =
      with {:ok, _} <- Ket.ID.decode(id, "uiv"),
           do:
             Repo.one(
               from(v in Version,
                 join: i in Item,
                 on: i.id == v.item_id,
                 where: v.id == ^id and i.project_id == ^pid
               )
             )

    if is_struct(found),
      do: {:ok, found},
      else: {:error, Error.new(:not_found, "UI version not found")}
  end

  @doc "The version `env_id` runs of `item_id`, or nil."
  def env_version(env_id, item_id) do
    Repo.one(
      from(e in EnvVersion,
        join: v in Version,
        on: v.id == e.version_id,
        where: e.env_id == ^env_id and e.item_id == ^item_id,
        select: v
      )
    )
  end

  @doc "Whether item `item_id` is bound in any env."
  def bound?(item_id), do: Repo.exists?(from(b in Binding, where: b.item_id == ^item_id))

  # --- bindings (19 §11.1) -----------------------------------------------------------------------------------

  @doc "A page of `env_id`'s bindings by slot."
  def bindings(env_id, opts),
    do:
      Repo.Page.query(
        from(b in Binding, where: b.env_id == ^env_id),
        [asc: :slot],
        opts[:limit],
        opts[:after]
      )

  @doc "Binding `slot` of `env_id`, or nil."
  def binding(env_id, slot), do: Repo.get_by(Binding, env_id: env_id, slot: slot)

  @doc """
  Binds `slot` of `env` to item `ref` with optional `variants`: `{:ok, binding, previous | nil}`. The slot's kind must
  be the item's; a survey slot names an existing survey (stored by its `srv_` id); variants map the variants of an
  experiment or a flag of the env to the item's variant keys (null = the base files).
  """
  @spec bind(map(), String.t(), String.t(), String.t(), map() | nil) ::
          {:ok, Binding.t(), Binding.t() | nil} | {:error, Error.t()}
  def bind(env, by, slot, ref, variants) do
    with {:ok, item} <- get(env.project_id, ref),
         {:ok, slot} <- slot(env, slot, item),
         {:ok, variants} <- variants(env, item, variants) do
      old = binding(env.id, slot)
      now = DateTime.utc_now()

      row = %Binding{
        env_id: env.id,
        slot: slot,
        item_id: item.id,
        variants: variants,
        updated_by: by,
        updated_at: now
      }

      Repo.insert!(row,
        on_conflict: {:replace, [:item_id, :variants, :updated_by, :updated_at]},
        conflict_target: [:env_id, :slot]
      )

      Delivery.invalidate(env.id)
      {:ok, binding(env.id, slot), old}
    end
  end

  @doc "Removes binding `slot` of `env_id` (the slot shows Ket's built-in UI again): `{:ok, removed}`."
  @spec unbind(String.t(), String.t()) :: {:ok, Binding.t()} | {:error, Error.t()}
  def unbind(env_id, slot) do
    case binding(env_id, slot) do
      nil ->
        {:error, Error.new(:not_found, "slot #{slot} is not bound")}

      b ->
        Repo.delete_all(from(x in Binding, where: x.env_id == ^env_id and x.slot == ^slot))
        Delivery.invalidate(env_id)
        {:ok, b}
    end
  end

  defp slot(env, slot, item) do
    {base, target} =
      case String.split(slot, ":", parts: 2) do
        [b, t] -> {b, t}
        [b] -> {b, nil}
      end

    cond do
      not Map.has_key?(@slot_kinds, base) ->
        invalid(
          "slot",
          "slot must be #{Enum.join(slots(), ", ")} (survey, survey_kit, in_app: optionally :<target>)"
        )

      target != nil and base not in @targeted ->
        invalid("slot", "#{base} takes no target")

      @slot_kinds[base] != item.kind ->
        invalid(
          "item",
          "#{item.path} is a #{item.kind} item; slot #{base} needs a #{@slot_kinds[base]} item"
        )

      true ->
        target(env, base, target)
    end
  end

  defp target(_env, base, nil), do: {:ok, base}

  defp target(env, base, ref) when base in ["survey", "survey_kit"] do
    case Surveys.get(env.project_id, ref) do
      {:ok, s} -> {:ok, "#{base}:#{s.id}"}
      {:error, _} -> {:error, Error.new(:not_found, "survey #{ref} not found", %{field: "slot"})}
    end
  end

  defp target(_env, "in_app", key) do
    if Regex.match?(@message_key, key),
      do: {:ok, "in_app:" <> key},
      else: invalid("slot", "in_app:<message key> needs a message key")
  end

  defp variants(_env, _item, nil), do: {:ok, nil}

  defp variants(env, item, %{} = v) do
    map = v["map"] || %{}

    with {:ok, source, keys} <- variant_source(env, v),
         :ok <- variant_map(map, keys),
         :ok <- item_variants(env, item, map) do
      {:ok, Map.put(source, "map", map)}
    end
  end

  defp variants(_env, _item, _), do: invalid("variants", "variants must be an object")

  defp variant_source(env, %{"experiment" => ref} = v)
       when is_binary(ref) and not is_map_key(v, "flag") do
    with {:ok, e} <- Ket.Experiments.get(env.id, ref) do
      flag = e.flag_id && Repo.get(Flag, e.flag_id)
      {:ok, %{"experiment" => e.id}, flag_variants(flag && flag.variants)}
    end
  end

  defp variant_source(env, %{"flag" => key} = v)
       when is_binary(key) and not is_map_key(v, "experiment") do
    with {:ok, f} <- Store.get(env.id, key),
         do: {:ok, %{"flag" => f.key}, flag_variants(f.variants)}
  end

  defp variant_source(_env, _v),
    do: invalid("variants", "variants need exactly one of experiment or flag, and map")

  defp flag_variants(vs) when is_list(vs),
    do: for(%{"key" => k} <- vs, is_binary(k), do: k)

  defp flag_variants(_), do: nil

  defp variant_map(map, keys) when is_map(map) and map_size(map) <= 50 do
    bad =
      Enum.find(map, fn {k, val} ->
        (keys != nil and k not in keys) or
          not (is_nil(val) or (is_binary(val) and Regex.match?(@variant, val)))
      end)

    case bad do
      nil ->
        :ok

      {k, _} ->
        invalid("variants", "map entry #{inspect(k)}: an unknown variant or a bad variant key")
    end
  end

  defp variant_map(_map, _keys),
    do: invalid("variants", "map must map at most 50 variants to variant keys or null")

  # the deployed version of the env, when there is one, must hold the mapped variant keys
  defp item_variants(env, item, map) do
    with %Version{output: %{"variants" => have}} <- env_version(env.id, item.id),
         [missing | _] <- for({_, k} <- map, is_binary(k), k not in have, do: k) do
      invalid(
        "variants",
        "#{item.path} has no variant #{missing} in #{env.slug}'s deployed commit"
      )
    else
      _ -> :ok
    end
  end

  defp invalid(field, msg), do: {:error, Error.new(:invalid_input, msg, %{field: field})}
end

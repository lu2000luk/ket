defmodule Ket.UiKit.Delivery do
  @moduledoc """
  Lazy delivery of custom UIs (19 §7, roadmap #375): the descriptors an SDK gets with `include: ["ui"]`, the
  immutable files behind `GET /u/v1/<publishable key>/<sha256>.<ext>`, and preview links (`uip_`, §13.6).

  A **descriptor** (about 300 bytes) names what one bound slot shows in the env: the item and the version its
  deployed commit holds (`id`, `v`, `kind`), the runtime (`rt`), the entry module and CSS with their SRI (`js`,
  `css`, `sri`), every module of the static graph to `<link rel=modulepreload integrity>` (`pre`: the runtime
  chunks, the entry and its chunks; a kit's lazy inputs are left out), `sandbox`, `prefetch`, `props`, `modal`,
  `motion`, the user's item `variant` and its `data` (props-only variants), the chosen locale's strings file
  (`str`: `[file, sri]`, the default locale's keys under it), `locale` and `dir`. Nothing else is sent until a UI
  is needed. Variants (19 §11.2) are resolved per user by the caller's `variant` function (the flag or the
  experiment's flag evaluated for the request); a variant with a `variants/<key>/` overlay has its own build.

  Files are content-addressed (`ui/<project>/<file>` in `Ket.Storage`); a file the env does not use (its deployed
  versions, their variants and strings, and the versions of its live preview links) answers 404.
  """
  import Ecto.Query, only: [from: 2]
  import Cachex.Spec, only: [hook: 1]

  alias Ket.{Error, Repo}
  alias Ket.Flags.Flag
  alias Ket.UiKit.{Binding, EnvVersion, Item, PreviewLink, Version}

  @cache Ket.UiKit.Cache
  @files_ttl_ms 30_000
  @preview_ttl_min 24 * 60
  @modal ~w(feedback_widget crash_dialog)
  @served_name ~r/\A[0-9a-f]{64}\.([a-z0-9]{1,8})\z/
  @types %{
    "js" => "text/javascript; charset=utf-8",
    "css" => "text/css; charset=utf-8",
    "json" => "application/json",
    "png" => "image/png",
    "jpg" => "image/jpeg",
    "jpeg" => "image/jpeg",
    "gif" => "image/gif",
    "webp" => "image/webp",
    "avif" => "image/avif",
    "svg" => "image/svg+xml",
    "ico" => "image/x-icon",
    "woff" => "font/woff",
    "woff2" => "font/woff2",
    "ttf" => "font/ttf",
    "otf" => "font/otf",
    "mp4" => "video/mp4",
    "webm" => "video/webm",
    "mp3" => "audio/mpeg",
    "wav" => "audio/wav",
    "lottie" => "application/zip"
  }
  @frame_dir Path.expand("../../../priv/ui_kit/frame", __DIR__)
  @external_resource Path.join(@frame_dir, "frame.js")
  @frame_js File.read!(Path.join(@frame_dir, "frame.js"))

  @doc false
  def child_spec(_),
    do:
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {5_000, [], []})]]]},
        id: @cache
      )

  # --- descriptors (19 §7.1) -----------------------------------------------------------------------------------

  @doc """
  The descriptors of `env_id`'s bound slots: `%{slot => descriptor}`. `opts`: `variant` (`fn flag_key -> the
  user's variant | nil`, for the keys of `variant_flags/1`), `locale` (the user's, e.g.
  `de-AT`), `platform` (`web` default; items whose `platforms` lack it are left out), `preview` (a `uip_` token:
  its version replaces the slot of its kind, marked `preview: true`).
  """
  @spec descriptors(String.t(), keyword()) :: %{String.t() => map()}
  def descriptors(env_id, opts \\ []) do
    variant = opts[:variant] || fn _ -> nil end
    platform = opts[:platform] || "web"

    bound =
      for {slot, variants, key, i, v} <- inputs(env_id),
          platform?(v, platform),
          d = descriptor(i, v, item_variant(variants, key, variant), opts[:locale]),
          d != nil,
          into: %{},
          do: {slot, d}

    case preview(env_id, opts[:preview], opts[:locale]) do
      {slot, d} -> Map.put(bound, slot, d)
      nil -> bound
    end
  end

  # the env's bound, deployed items `{slot, variants, flag key, item, version}`, cached: every page view with
  # `include: ["ui"]` reads them; deploy, bind and unbind invalidate (`invalidate/1`), experiments within the TTL
  defp inputs(env_id) do
    case Cachex.get(@cache, {:inputs, env_id}) do
      {:ok, rows} when is_list(rows) ->
        rows

      _ ->
        rows =
          for {b, v, i} <-
                Repo.all(
                  from(b in Binding,
                    join: e in EnvVersion,
                    on: e.env_id == b.env_id and e.item_id == b.item_id,
                    join: v in Version,
                    on: v.id == e.version_id,
                    join: i in Item,
                    on: i.id == b.item_id,
                    where: b.env_id == ^env_id,
                    order_by: [asc: b.slot],
                    select: {b, v, i}
                  )
                ),
              do: {b.slot, b.variants, flag_key(env_id, b.variants), i, v}

        _ = Cachex.put(@cache, {:inputs, env_id}, rows, expire: @files_ttl_ms)
        rows
    end
  end

  @doc "Drops `env_id`'s cached descriptor inputs and served file set (after a deploy, bind, unbind or preview link)."
  def invalidate(env_id) do
    _ = Cachex.del(@cache, {:inputs, env_id})
    _ = Cachex.del(@cache, {:files, env_id})
    :ok
  end

  # the user's item variant key: the flag variant through the binding's map (unmapped or null = base files)
  defp item_variant(%{"map" => map}, key, fun) when is_map(map) and is_binary(key) do
    case fun.(key) do
      k when is_binary(k) -> map[k]
      _ -> nil
    end
  end

  defp item_variant(_, _, _), do: nil

  @doc "The flag keys the variant bindings of `env_id` are resolved by (a binding's flag, or its experiment's)."
  def variant_flags(env_id) do
    for({_, _, key, _, _} <- inputs(env_id), is_binary(key), do: key) |> Enum.uniq()
  end

  defp flag_key(_env_id, %{"flag" => key}) when is_binary(key), do: key

  defp flag_key(env_id, %{"experiment" => id}) when is_binary(id) do
    with {:ok, e} <- Ket.Experiments.get(env_id, id),
         %Flag{key: key} <- e.flag_id && Repo.get(Flag, e.flag_id) do
      key
    else
      _ -> nil
    end
  end

  defp flag_key(_env_id, _), do: nil

  defp platform?(%Version{output: out}, platform),
    do: platform in (get_in(out, ["manifest", "platforms"]) || ["web"])

  @doc "The descriptor of `version` of `item` for item variant `variant` (nil = base) and `locale`, or nil."
  def descriptor(
        %Item{} = item,
        %Version{output: %{"build" => %{} = base} = out} = v,
        variant,
        locale
      ) do
    m = out["manifest"] || %{}
    variant = if variant in (out["variants"] || []), do: variant
    b = (variant && get_in(base, ["variants", variant])) || base
    {loc, str} = pick_locale(b["strings"] || %{}, m, locale)

    %{
      "id" => item.id,
      "kind" => item.kind,
      "v" => v.id,
      "rt" => v.runtime,
      "modal" => item.kind in @modal,
      "variant" => variant,
      "data" => variant && get_in(m, ["variants", variant, "props"]),
      "str" => str && [str["file"], str["sri"]],
      "locale" => loc,
      "dir" => dir(m, loc)
    }
    |> Map.merge(files(item, b))
    |> Map.merge(settings(m))
    |> Map.reject(fn {_, x} -> is_nil(x) end)
  end

  def descriptor(_item, _version, _variant, _locale), do: nil

  # the module graph to preload: runtime chunks, the item's chunks (a kit's are its lazy inputs) and the entry
  defp files(item, b) do
    sri = b["integrity"] || %{}
    chunks = if item.kind == "survey_kit", do: [], else: b["chunks"] || []
    pre = Enum.uniq(get_in(b, ["runtime", "files"]) || []) ++ chunks ++ [b["entry"]]

    %{
      "js" => b["entry"],
      "css" => b["css"],
      "sri" => %{"js" => sri[b["entry"]], "css" => b["css"] && sri[b["css"]]},
      "pre" => for(f <- pre, do: [f, sri[f]])
    }
  end

  defp settings(m) do
    %{
      "sandbox" => m["sandbox"] || "shadow",
      "prefetch" => m["prefetch"] || "show",
      "props" => m["props"] || "static",
      "motion" => m["motion"]
    }
  end

  # the exact tag, then its language, then the item's default locale
  defp pick_locale(strings, m, locale) do
    default = get_in(m, ["locales", "default"]) || "en"
    lang = locale && locale |> String.split(["-", "_"]) |> hd() |> String.downcase()

    l =
      Enum.find([locale, lang, default], &(is_binary(&1) and Map.has_key?(strings, &1))) ||
        default

    {l, strings[l]}
  end

  defp dir(m, l) do
    rtl = get_in(m, ["locales", "rtl"]) || []
    lang = l |> String.split(["-", "_"]) |> hd()
    if l in rtl or lang in rtl or lang in ~w(ar he fa ur), do: "rtl", else: "ltr"
  end

  @doc "The descriptor of `slot` (`in_app:<key>`, `survey:<id>`, …) in `descriptors`, else its base slot's, else nil."
  def pick(descriptors, slot) when is_binary(slot),
    do: descriptors[slot] || descriptors[slot |> String.split(":", parts: 2) |> hd()]

  @doc """
  The env's survey UI for served survey `survey_id` (19 §7.1, §9.2: the `ui` key of a served survey), from
  `descriptors`: the template is the `survey:<id>` binding, else the survey's own `ui.template` item (`items`, its
  version deployed in `env_id`), else the env default `survey`; the kit likewise (`survey_kit:<id>`, `ui.kit`,
  `survey_kit`). `locale` picks the strings of an own item.
  """
  def survey_ui(descriptors, survey_id, items \\ nil, env_id \\ nil, locale \\ nil) do
    own = fn k -> own_descriptor(env_id, (items || %{})[k], locale) end

    %{
      "template" =>
        descriptors["survey:" <> survey_id] || own.("template") || descriptors["survey"],
      "kit" => descriptors["survey_kit:" <> survey_id] || own.("kit") || descriptors["survey_kit"]
    }
    |> Map.reject(fn {_, x} -> is_nil(x) end)
    |> then(&if &1 == %{}, do: nil, else: &1)
  end

  defp own_descriptor(env_id, item_id, locale) when is_binary(env_id) and is_binary(item_id) do
    # one query: this runs on the /f/v1/evaluate hot path for each served survey
    from(i in Item,
      join: e in EnvVersion,
      on: e.item_id == i.id and e.env_id == ^env_id,
      join: v in Version,
      on: v.id == e.version_id,
      where: i.id == ^item_id,
      select: {i, v}
    )
    |> Repo.one()
    |> case do
      {item, v} -> descriptor(item, v, nil, locale)
      nil -> nil
    end
  end

  defp own_descriptor(_env_id, _item_id, _locale), do: nil

  # --- files (19 §7.2) -------------------------------------------------------------------------------------------

  @doc "The content type of a served file name, or nil when it is not a `<sha256>.<ext>` name of a known type."
  def content_type(file) do
    case Regex.run(@served_name, file) do
      [_, ext] -> @types[ext]
      _ -> nil
    end
  end

  @doc "Whether `env_id` uses `file` (a deployed version, a variant, a strings file or a live preview link's)."
  # a miss never reloads the set (anyone with the public key can ask for random names): it refreshes once per TTL,
  # and deploys and preview links invalidate it
  def served?(env_id, file) do
    case Cachex.get(@cache, {:files, env_id}) do
      {:ok, %MapSet{} = set} -> MapSet.member?(set, file)
      _ -> MapSet.member?(refresh(env_id), file)
    end
  end

  defp refresh(env_id) do
    now = DateTime.utc_now()

    ids =
      Repo.all(from(e in EnvVersion, where: e.env_id == ^env_id, select: e.version_id)) ++
        Repo.all(
          from(p in PreviewLink,
            where: p.env_id == ^env_id and p.expires_at > ^now,
            select: p.version_id
          )
        )

    set =
      from(v in Version, where: v.id in ^Enum.uniq(ids), select: v.output)
      |> Repo.all()
      |> Enum.flat_map(fn out -> build_files(out["build"]) end)
      |> MapSet.new()

    _ = Cachex.put(@cache, {:files, env_id}, set, expire: @files_ttl_ms)
    set
  end

  defp build_files(%{} = b) do
    own =
      [b["entry"], b["css"]] ++
        (b["chunks"] || []) ++
        (get_in(b, ["runtime", "files"]) || []) ++
        for(%{"file" => f} <- b["assets"] || [], do: f) ++
        for({_, %{"file" => f}} <- b["strings"] || %{}, do: f)

    Enum.reject(own, &is_nil/1) ++
      Enum.flat_map(b["variants"] || %{}, fn {_, vb} -> build_files(vb) end)
  end

  defp build_files(_), do: []

  @doc "The stored bytes of `file` for the env's project."
  def file(project_id, file), do: Ket.Storage.get("ui/#{project_id}/#{file}")

  @doc """
  The iframe host page (19 §7.3, `sandbox: "iframe"`): an empty document whose module script, `frame.js`, mounts the
  item it is sent over `postMessage` and proxies the actions back to the parent page.
  """
  def frame_html,
    do:
      ~s(<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><script type="module" src="frame.js"></script></head><body style="margin:0;background:transparent"></body></html>)

  @doc "The iframe host page's script (`priv/ui_kit/frame/frame.js`)."
  def frame_js, do: @frame_js

  # --- preview links (19 §13.6) ----------------------------------------------------------------------------------

  @doc """
  Creates a preview link of `env` for item `item` (`uik_` id or path): `version` (a `uiv_` id; default the env's
  deployed version, else the item's newest), `variant` (an item variant key), `ttl_minutes` (default and maximum
  24 h). Opening a page with `?ket_ui_preview=<id>` shows that version in place of the slot of its kind.
  """
  @spec create_preview_link(map(), String.t(), String.t(), map()) ::
          {:ok, PreviewLink.t(), Item.t()} | {:error, Error.t()}
  def create_preview_link(env, by, item_ref, attrs) do
    ttl = attrs[:ttl_minutes] || @preview_ttl_min

    with {:ok, item} <- Ket.UiKit.get(env.project_id, item_ref),
         :ok <- previewable(item),
         {:ok, v} <- preview_version(env, item, attrs[:version]),
         :ok <- preview_variant(v, attrs[:variant]),
         :ok <- ttl_ok(ttl) do
      row = %PreviewLink{
        env_id: env.id,
        version_id: v.id,
        variant: attrs[:variant],
        created_by: by,
        expires_at: DateTime.add(DateTime.utc_now(), ttl * 60, :second)
      }

      link = Repo.insert!(row)
      invalidate(env.id)
      {:ok, link, item}
    end
  end

  defp previewable(%Item{kind: k}) when k in ~w(email component survey_kit),
    do: invalid("item", "a #{k} item is not shown on a page")

  defp previewable(_), do: :ok

  defp preview_version(env, item, nil) do
    case Ket.UiKit.env_version(env.id, item.id) || List.first(Ket.UiKit.versions(item.id, 1)) do
      %Version{} = v -> compiled(v)
      nil -> {:error, Error.new(:not_found, "#{item.path} has no version yet: push it first")}
    end
  end

  defp preview_version(env, item, id) do
    with {:ok, v} <- Ket.UiKit.version(env.project_id, id) do
      if v.item_id == item.id,
        do: compiled(v),
        else: invalid("version", "#{id} is not a version of #{item.path}")
    end
  end

  defp compiled(%Version{output: %{"build" => %{}}} = v), do: {:ok, v}
  defp compiled(_), do: invalid("version", "the version is not compiled")

  defp preview_variant(_v, nil), do: :ok

  defp preview_variant(v, k) do
    if k in (v.output["variants"] || []),
      do: :ok,
      else: invalid("variant", "the version has no variant #{k}")
  end

  defp ttl_ok(t) when is_integer(t) and t >= 1 and t <= @preview_ttl_min, do: :ok
  defp ttl_ok(_), do: invalid("ttl_minutes", "ttl_minutes must be 1..#{@preview_ttl_min}")

  @doc "Revokes preview link `id` of `env_id`: `{:ok, removed}`."
  def revoke_preview_link(env_id, id) do
    case Repo.get_by(PreviewLink, id: id, env_id: env_id) do
      nil ->
        {:error, Error.new(:not_found, "preview link not found")}

      p ->
        Repo.delete!(p)
        invalidate(env_id)
        {:ok, p}
    end
  end

  @doc "A page of `env_id`'s live preview links, newest first."
  def preview_links(env_id, opts) do
    now = DateTime.utc_now()

    Repo.Page.query(
      from(p in PreviewLink, where: p.env_id == ^env_id and p.expires_at > ^now),
      [desc: :id],
      opts[:limit],
      opts[:after]
    )
  end

  @doc "`%{version_id => item_id}` of `version_ids`."
  def version_items(version_ids),
    do:
      Repo.all(from(v in Version, where: v.id in ^version_ids, select: {v.id, v.item_id}))
      |> Map.new()

  @doc "`{slot, descriptor}` of a live preview link `token` of `env_id`, or nil."
  def preview(_env_id, nil, _locale), do: nil

  def preview(env_id, token, locale) when is_binary(token) do
    now = DateTime.utc_now()

    with {:ok, _} <- Ket.ID.decode(token, "uip"),
         {%PreviewLink{} = p, %Version{} = v, %Item{} = i} <-
           Repo.one(
             from(p in PreviewLink,
               join: v in Version,
               on: v.id == p.version_id,
               join: i in Item,
               on: i.id == v.item_id,
               where: p.id == ^token and p.env_id == ^env_id and p.expires_at > ^now,
               select: {p, v, i}
             )
           ),
         %{} = d <- descriptor(i, v, p.variant, locale) do
      {i.kind, Map.put(d, "preview", true)}
    else
      _ -> nil
    end
  end

  def preview(_env_id, _token, _locale), do: nil

  defp invalid(field, msg), do: {:error, Error.new(:invalid_input, msg, %{field: field})}
end

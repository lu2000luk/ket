defmodule Ket.AI.Catalog do
  @moduledoc """
  The model catalog (04 §6.1): per `(provider, upstream_model)` the model `kind` (§24.1), context window, max output,
  prices, cache mode and capabilities.

  Sources, highest priority first:

    1. the project's overrides (`ai_catalog_overrides`, `override/4`): fields merged over the base row (`null`
       clears one); a model in no other source (a custom provider's, a self-hosted one) is declared here;
    2. the synced catalog (`ai_catalog_entries`, `sync/1`, the daily `Ket.AI.Jobs.CatalogSync` from OpenRouter's
       `/models` when `KET_AI_CATALOG_SYNC=true`), one row per change so `entry_at/4` prices any past time exactly;
    3. the shipped `priv/ai/catalog.json`, refreshed each release.

  Base rows are keyed by **source**, a preset id of `priv/ai/presets.json`. A provider reads the sources whose preset
  has its apiType and `base_url` host, plus its apiType itself for the single-vendor protocols (`openrouter`,
  `anthropic`, `google`), first match wins (`sources/1`). An `openai`-type provider on any other host (vLLM,
  Ollama, …) has no base rows: declare its models with overrides.

  Prices are integers: token prices in micro-USD per million tokens, `price_request` / `price_image` /
  `price_*_second` / `price_char_in` / `price_search_unit` in micro-USD per unit. The merged base catalog lives in
  `:persistent_term` (reloaded after a sync and on `:ai_catalog_changed`); overrides are read per project and kept
  in the env snapshot (`Ket.AI.Snapshot`).
  """
  import Ecto.Query

  alias Ket.AI.{
    AbortPolicy,
    CatalogEntry,
    CatalogOverride,
    ParamMatrix,
    Presets,
    ProviderRow,
    Providers,
    Snapshot
  }

  alias Ket.AI.Catalog.OpenRouter
  alias Ket.{Error, Repo, Tenancy}

  @path Path.expand("../../../priv/ai/catalog.json", __DIR__)
  @external_resource @path
  @shipped_doc @path |> File.read!() |> Jason.decode!()
  @shipped_from @shipped_doc |> Map.fetch!("effective_from") |> DateTime.from_iso8601() |> elem(1)
  # `verify` marks a fact to re-check against the vendor's docs: it stays in the file, never in a served row
  @shipped @shipped_doc
           |> Map.fetch!("sources")
           |> Map.new(fn {src, models} ->
             {src, Map.new(models, fn {m, d} -> {m, Map.delete(d, "verify")} end)}
           end)

  @key {__MODULE__, :base}
  @sync_url "https://openrouter.ai/api/v1/models"
  @sync_source "openrouter"

  @ints ~w(context_window max_output default_max_tokens cache_min_tokens max_documents price_input price_output
    price_cache_read price_cache_write_5m price_cache_write_1h price_cache_write_30m price_cache_write_12h
    price_request price_image price_audio_second_in price_audio_second_out price_video_second price_char_in
    price_search_unit)
  @kinds ~w(chat embedding rerank image video tts stt decision)
  @kind_atoms Map.new(Ket.AI.Adapter.kinds(), &{Atom.to_string(&1), &1})
  @cache_modes ~w(explicit_markers automatic implicit none)
  @capabilities ~w(tools vision pdf audio video json_schema reasoning forced_tool_choice sampling_params
    mid_conversation_system budget_tokens mid_conversation_effort thinking_required supports_rerank)
  @efforts ~w(none minimal low medium high xhigh max)
  @fields Map.merge(Map.new(@ints, &{&1, :integer}), %{
            "kind" => {:enum, @kinds},
            # request params of an openai provider (04 §5.3, `Ket.AI.ParamCorrections`): the output-cap field of a
            # Chat body, params never sent (replaces the provider's list) and the reasoning_effort sent instead
            "max_tokens_param" => {:enum, ~w(max_tokens max_completion_tokens)},
            "drop_params" => {:list, Ket.AI.ParamCorrections.droppable()},
            "force_reasoning_effort" => {:enum, Ket.AI.ParamCorrections.efforts()},
            "name" => :string,
            "tokenizer" => :string,
            # ISO date (`2025-09-29`, or year / year-month) the vendor released the model
            "release_date" => :string,
            "cache_mode" => {:enum, @cache_modes},
            "billing" => {:enum, ~w(tokens chars seconds)},
            "capabilities" => {:list, @capabilities},
            # reasoning efforts the model accepts (none: no effort leaves the default; absent: the param matrix, else
            # any, passed through) and the one it uses when the request sets none (04 §5.3)
            "effort_levels" => {:list, @efforts},
            "default_effort" => {:enum, @efforts},
            "formats" => {:list, nil},
            "unit_prices" => :map
          })
  @max_override_bytes 16_384

  @type entry :: %{
          data: map(),
          origin: String.t(),
          overridden: boolean(),
          effective_from: DateTime.t() | nil
        }

  @doc "The catalog fields and their types (`:integer`, `:string`, `:map`, `{:enum, values}`, `{:list, values}`)."
  def fields, do: @fields

  @doc "The capability names (04 §6.1)."
  def capabilities, do: @capabilities

  @doc "The model kinds as strings."
  def kinds, do: @kinds

  @doc "The kind atom of a catalog `data` map (`:chat` when it has none)."
  @spec kind(map() | nil) :: atom()
  def kind(%{"kind" => k}), do: Map.get(@kind_atoms, k, :chat)
  def kind(_), do: :chat

  @doc "Whether the daily sync is on (`KET_AI_CATALOG_SYNC`, default true)."
  def sync_enabled?, do: Keyword.get(config(), :catalog_sync, true)

  defp config, do: Application.get_env(:ket, Ket.AI, [])

  # --- base catalog -----------------------------------------------------------------------------------------------

  @doc "The shipped plus synced catalog: `%{source => %{model => entry}}` (cached)."
  @spec base() :: %{String.t() => %{String.t() => entry()}}
  def base do
    case :persistent_term.get(@key, nil) do
      nil -> reload()
      b -> b
    end
  end

  @doc "Rebuilds the cached base catalog on this node (after a sync, or on `:ai_catalog_changed`)."
  def reload do
    case synced_current() do
      {:ok, rows} ->
        b = merge_synced(shipped(), rows)
        :persistent_term.put(@key, b)
        b

      # the app DB is not reachable from this process yet: serve the shipped rows, retry on the next call
      :error ->
        shipped()
    end
  end

  @doc "Drops this node's cached base catalog (the next `base/0` rebuilds it)."
  def invalidate, do: :persistent_term.erase(@key)

  defp shipped do
    Map.new(@shipped, fn {src, models} ->
      {src,
       Map.new(models, fn {m, d} ->
         {m, %{data: d, origin: "shipped", overridden: false, effective_from: @shipped_from}}
       end)}
    end)
  end

  defp merge_synced(base, rows) do
    Enum.reduce(rows, base, fn r, acc ->
      models = Map.get(acc, r.source, %{})

      models =
        if r.data["removed"] == true,
          do: Map.delete(models, r.upstream_model),
          else:
            Map.put(models, r.upstream_model, %{
              data: r.data,
              origin: "sync",
              overridden: false,
              effective_from: r.effective_from
            })

      Map.put(acc, r.source, models)
    end)
  end

  # the latest row per (source, model)
  # every synced row, oldest first: folding them leaves the latest per (source, model)
  # shortcut: reads the whole history (ecto_libsql has no join on a subquery); a few rows per price change, fine for
  # years of daily syncs, switch to a "current" flag column if it ever grows large
  defp synced_current do
    {:ok, Repo.all(from(e in CatalogEntry, order_by: [asc: e.effective_from]))}
  rescue
    _ in [DBConnection.ConnectionError, DBConnection.OwnershipError] -> :error
  end

  @doc """
  The base sources of a provider (or provider row), in priority order: presets with its apiType and `base_url`
  host, then the apiType itself for `openrouter`, `anthropic` and `google`.
  """
  @spec sources(map()) :: [String.t()]
  def sources(%{api_type: type, base_url: url}) do
    t = to_string(type)
    host = host(url)

    by_host =
      for p <- Presets.all(),
          p["api_type"] == t,
          host != nil and host(p["base_url"]) == host,
          do: p["id"]

    Enum.uniq(by_host ++ if(type in [:openrouter, :anthropic, :google], do: [t], else: []))
  end

  defp host(url) when is_binary(url), do: URI.parse(url).host
  defp host(_), do: nil

  # --- lookups ----------------------------------------------------------------------------------------------------

  @doc "A project's overrides: `%{{provider_id, model} => %{data, updated_at}}`."
  @spec overrides(String.t() | nil) :: map()
  def overrides(nil), do: %{}

  def overrides(project_id) do
    from(o in CatalogOverride, where: o.project_id == ^project_id)
    |> Repo.all()
    |> Map.new(
      &{{&1.provider_id, &1.upstream_model}, %{data: &1.data, updated_at: &1.updated_at}}
    )
  end

  @doc "The current entry of `model` on provider `p` (overrides from `overrides/1`), nil when no source has it."
  @spec entry(map(), String.t(), map()) :: entry() | nil
  def entry(p, model, overrides \\ %{}) do
    base = Enum.find_value(sources(p), fn s -> get_in(base(), [s, model]) end)
    with_override(base, Map.get(overrides, {p.id, model}))
  end

  defp with_override(nil, nil), do: nil
  defp with_override(base, nil), do: base

  defp with_override(nil, ov),
    do: %{
      data: clean(ov.data),
      origin: "override",
      overridden: true,
      effective_from: ov.updated_at
    }

  defp with_override(base, ov),
    do: %{base | data: clean(Map.merge(base.data, ov.data)), overridden: true}

  defp clean(data), do: Map.reject(data, fn {_, v} -> is_nil(v) end)

  @doc "Every model of provider `p`: `%{model => entry}` (base sources merged, first wins, then overrides)."
  @spec models(map(), map()) :: %{String.t() => entry()}
  def models(p, overrides \\ %{}) do
    b = base()

    base_models =
      p
      |> sources()
      |> Enum.reverse()
      |> Enum.reduce(%{}, fn s, acc -> Map.merge(acc, Map.get(b, s, %{})) end)

    own = for {{pid, m}, _} <- overrides, pid == p.id, do: m

    (Map.keys(base_models) ++ own)
    |> Enum.uniq()
    |> Map.new(fn m -> {m, with_override(base_models[m], Map.get(overrides, {p.id, m}))} end)
  end

  @doc """
  The entry of `model` on `p` as it was at `at` (04 §6.1: historical cost recomputation): the synced row in effect
  then, else the shipped one, with the project's current override merged.
  """
  @spec entry_at(map(), String.t(), DateTime.t(), map()) :: entry() | nil
  def entry_at(p, model, %DateTime{} = at, overrides \\ %{}) do
    base = Enum.find_value(sources(p), &source_entry_at(&1, model, at))
    with_override(base, Map.get(overrides, {p.id, model}))
  end

  defp source_entry_at(s, model, at) do
    case synced_at(s, model, at) do
      %CatalogEntry{data: %{"removed" => true}} ->
        nil

      %CatalogEntry{} = r ->
        %{data: r.data, origin: "sync", overridden: false, effective_from: r.effective_from}

      nil ->
        shipped_entry(get_in(@shipped, [s, model]))
    end
  end

  defp shipped_entry(nil), do: nil

  defp shipped_entry(d),
    do: %{data: d, origin: "shipped", overridden: false, effective_from: @shipped_from}

  defp synced_at(source, model, at) do
    Repo.one(
      from(e in CatalogEntry,
        where: e.source == ^source and e.upstream_model == ^model and e.effective_from <= ^at,
        order_by: [desc: e.effective_from],
        limit: 1
      )
    )
  end

  @doc """
  The cost of `usage` (`Ket.AI.Usage` fields) at the prices of `data`, in micro-USD: `{micros, missing_price?}`.
  An upstream-reported cost (`upstream_cost_micros`) wins (04 §24.1). Tokens are priced per million, plus
  `price_request`, plus the non-token units of §24.1 per unit: `images_out` × `price_image` (or
  `unit_prices.image["<size>:<quality>"]` with `variant`), `video_seconds` × `price_video_second` (or
  `unit_prices.video_second["<resolution>"]`), `audio_seconds_in/out` × `price_audio_second_in/out`, `input_chars`
  × `price_char_in`, `search_units` × `price_search_unit`. A used unit or token field without a price sets
  `missing_price?`. A row's `billing` (`tokens`, `chars`, `seconds`) prices only those fields: the others are
  informational (a TTS row billed in chars still records its output seconds).
  """
  @spec cost(map() | nil, map(), String.t() | nil) :: {non_neg_integer(), boolean()}
  def cost(data, usage, variant \\ nil)
  def cost(_data, %{upstream_cost_micros: c}, _variant) when is_integer(c), do: {c, false}
  def cost(nil, _usage, _variant), do: {0, true}

  def cost(data, usage, variant) do
    parts = token_parts(data, usage)
    units = unit_parts(data, usage, variant)

    missing = Enum.any?(parts ++ units, fn {n, p} -> n > 0 and not is_integer(p) end)
    sum = Enum.reduce(parts, 0, fn {n, p}, acc -> acc + n * if(is_integer(p), do: p, else: 0) end)

    unit_sum =
      Enum.reduce(units, 0, fn {n, p}, acc ->
        acc + if(is_integer(p), do: round(n * p), else: 0)
      end)

    request = if is_integer(data["price_request"]), do: data["price_request"], else: 0
    # never 0 for a priced token count, so a stream of tiny requests still reaches a budget
    {max(div(sum + 500_000, 1_000_000), min(sum, 1)) + unit_sum + request, missing}
  end

  defp token_parts(data, usage) do
    for {f, price} <- [
          input: "price_input",
          output: "price_output",
          cache_read: "price_cache_read",
          cache_write_5m: "price_cache_write_5m",
          cache_write_1h: "price_cache_write_1h"
        ],
        billed?(data["billing"], f),
        do: {Map.get(usage, f, 0) || 0, data[price]}
  end

  defp unit_parts(data, usage, variant) do
    for {f, price, table} <- [
          {:images_out, "price_image", "image"},
          {:video_seconds, "price_video_second", "video_second"},
          {:audio_seconds_in, "price_audio_second_in", nil},
          {:audio_seconds_out, "price_audio_second_out", nil},
          {:input_chars, "price_char_in", nil},
          {:search_units, "price_search_unit", nil}
        ],
        billed?(data["billing"], f),
        do:
          {Map.get(usage, f, 0) || 0,
           unit_price(data, price, table, variant) || in_tokens(f, usage, data)}
  end

  # a model that bills its images as output tokens (gpt-image, Gemini image) has no per-image price (04 §24.1)
  defp in_tokens(:images_out, usage, data),
    do: if((Map.get(usage, :output, 0) || 0) > 0 and is_integer(data["price_output"]), do: 0)

  defp in_tokens(_f, _usage, _data), do: nil

  @token_fields [:input, :output, :cache_read, :cache_write_5m, :cache_write_1h]

  defp billed?("tokens", f), do: f in @token_fields
  defp billed?("chars", f), do: f == :input_chars
  defp billed?("seconds", f), do: f in [:audio_seconds_in, :audio_seconds_out]
  defp billed?(_none, _f), do: true

  # a variant price (`unit_prices.<table>.<variant>`) beats the flat one
  defp unit_price(data, flat, table, variant) do
    with t when is_binary(t) <- table,
         v when is_binary(v) <- variant,
         %{} = prices <- data["unit_prices"],
         %{} = by_variant <- prices[t],
         p when is_integer(p) and p >= 0 <- by_variant[v] || partial_price(by_variant, v) do
      p
    else
      _ -> data[flat]
    end
  end

  # a variant missing a part (`"1792x1024"`, `"hd"`: the provider fills its default) takes the cheapest key holding
  # every given part, so an omitted `quality` is not billed at the flat (cheapest) tier
  defp partial_price(by_variant, v) do
    parts = String.split(v, ":")

    by_variant
    |> Enum.filter(fn {k, p} ->
      is_integer(p) and p >= 0 and Enum.all?(parts, &(&1 in String.split(k, ":")))
    end)
    |> Enum.map(&elem(&1, 1))
    |> Enum.min(fn -> nil end)
  end

  @doc """
  The default target of `ket.decider` (04 §7.5) among `providers` (usable ones): a `decision`-kind model first, else
  the cheapest priced chat model with `json_schema`; `:free` variants are skipped. `{provider, model}` or nil.
  """
  @spec cheapest_decider([map()], map()) :: {map(), String.t()} | nil
  def cheapest_decider(providers, overrides) do
    candidates =
      for p <- providers,
          p.usable,
          {m, e} <- models(p, overrides),
          not String.ends_with?(m, ":free"),
          decider?(e.data),
          is_integer(e.data["price_input"]) and is_integer(e.data["price_output"]),
          do:
            {{kind(e.data) != :decision, e.data["price_input"] + e.data["price_output"], p.slug,
              m}, p, m}

    case Enum.min_by(candidates, &elem(&1, 0), fn -> nil end) do
      nil -> nil
      {_, p, m} -> {p, m}
    end
  end

  @doc """
  The default target of `ket.judge` (04 §13.3) among `providers` (usable ones): the cheapest priced chat model with
  `json_schema` (`:free` variants skipped), `{provider, model}` or nil.
  """
  @spec cheapest_structured([map()], map()) :: {map(), String.t()} | nil
  def cheapest_structured(providers, overrides) do
    candidates =
      for p <- providers,
          p.usable,
          {m, e} <- models(p, overrides),
          not String.ends_with?(m, ":free"),
          kind(e.data) == :chat and "json_schema" in (e.data["capabilities"] || []),
          is_integer(e.data["price_input"]) and is_integer(e.data["price_output"]),
          do: {{e.data["price_input"] + e.data["price_output"], p.slug, m}, p, m}

    case Enum.min_by(candidates, &elem(&1, 0), fn -> nil end) do
      nil -> nil
      {_, p, m} -> {p, m}
    end
  end

  defp decider?(d),
    do: kind(d) == :decision or (kind(d) == :chat and "json_schema" in (d["capabilities"] || []))

  # --- browsing (Ops) ---------------------------------------------------------------------------------------------

  @doc """
  The catalog of an environment for the browser (04 §18.2): every model of every provider in its effective set,
  with its direct-access state. Filters (all optional): `provider_id`, `kind`, `capability`, `q` (substring of the
  model id or name, case-insensitive). Sorted by `<slug>/<model>`.
  """
  @spec browse(String.t(), map()) :: [map()]
  def browse(env_id, filters \\ %{}) do
    snap = Snapshot.get(env_id)
    q = filters[:q] && String.downcase(filters[:q])

    for {_slug, p} <- snap.providers,
        filters[:provider_id] in [nil, p.id],
        {m, e} <- models(p, Map.get(snap, :overrides, %{})),
        filters[:kind] in [nil, e.data["kind"] || "chat"],
        filters[:capability] in [nil | e.data["capabilities"] || []],
        q == nil or String.contains?(String.downcase(m <> " " <> (e.data["name"] || "")), q) do
      view(p, m, e, snap)
    end
    |> Enum.sort_by(& &1.model)
  end

  @doc "One model of `env_id`'s catalog (`not_found` when the provider is not in its effective set)."
  @spec get(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, provider_id, model) do
    snap = Snapshot.get(env_id)

    case Enum.find(Map.values(snap.providers), &(&1.id == provider_id)) do
      nil ->
        {:error, Error.new(:not_found, "no provider #{inspect(provider_id)} in this environment")}

      p ->
        case entry(p, model, Map.get(snap, :overrides, %{})) do
          nil ->
            {:error,
             Error.new(
               :not_found,
               "#{p.slug}/#{model} is not in the catalog (ai_catalog.override)"
             )}

          e ->
            {:ok, view(p, model, e, snap)}
        end
    end
  end

  @doc """
  Every `{provider_id, upstream_model}` with direct access on in `snap` (OD-57): the explicit ones, plus, with the
  project/env default on, every catalog model of its providers without an explicit "off".
  """
  @spec direct_pairs(map()) :: [{String.t(), String.t()}]
  def direct_pairs(snap) do
    defaults =
      if Map.get(snap, :direct_default, false) do
        overrides = Map.get(snap, :overrides, %{})

        for {_slug, p} <- snap.providers,
            {m, _e} <- models(p, overrides),
            match?({_, abort} when abort != nil, Snapshot.direct_state(snap, {p.id, m}, true)),
            do: {p.id, m}
      else
        []
      end

    Enum.uniq(Map.keys(snap.direct) ++ defaults)
  end

  defp view(p, m, e, snap) do
    # the entry exists: every viewed model is in the catalog
    {source, abort} = Snapshot.direct_state(snap, {p.id, m}, true)

    %{
      provider_id: p.id,
      provider_slug: p.slug,
      upstream_model: m,
      model: "#{p.slug}/#{m}",
      origin: e.origin,
      overridden: e.overridden,
      effective_from: e.effective_from,
      direct_access: abort != nil,
      direct_access_source: Atom.to_string(source),
      on_client_abort: AbortPolicy.label(abort),
      data: e.data
    }
    |> Map.merge(effort_view(p.api_type, m, e.data))
  end

  # the effective reasoning efforts (04 §5.3): the row's, else the param matrix's; nil when unknown (every level is
  # sent) or when efforts become thinking budgets
  defp effort_view(api_type, m, data) do
    f = ParamMatrix.flags(api_type, m, data)
    known = f.effort_levels not in [[], ParamMatrix.efforts()]

    %{
      effort_levels: if(known, do: Enum.map(f.effort_levels, &Atom.to_string/1)),
      default_effort: f.default_effort && Atom.to_string(f.default_effort)
    }
  end

  # --- overrides --------------------------------------------------------------------------------------------------

  @doc """
  Sets (replaces) the project's override of `(provider_id, model)` with `data` (catalog fields; `null` clears a base
  field), or removes it with `data = nil`. The provider must be the project's or its org's. `merge: true` merges
  `data` into the existing override instead. Returns `{override_or_nil, previous_or_nil}`.
  """
  @spec override(String.t(), String.t(), String.t(), map() | nil, keyword()) ::
          {:ok, {CatalogOverride.t() | nil, CatalogOverride.t() | nil}} | {:error, Error.t()}
  def override(project_id, provider_id, model, data, opts \\ []) do
    with {:ok, prj} <- project(project_id),
         {:ok, _} <- provider_of(prj, provider_id),
         :ok <- valid_model(model),
         {:ok, data} <- validate(data),
         prev =
           Repo.get_by(CatalogOverride,
             project_id: project_id,
             provider_id: provider_id,
             upstream_model: model
           ),
         {:ok, data} <- merged(data, prev, Keyword.get(opts, :merge, false)) do
      result = put_override(project_id, provider_id, model, data, prev)
      Repo.after_commit(fn -> Snapshot.flush(:all, prj.org_id) end)
      {:ok, {result, prev}}
    end
  end

  # the merged data is validated again: together the two may pass the size limit
  defp merged(data, %CatalogOverride{data: old}, true) when is_map(data) and is_map(old),
    do: validate(Map.merge(old, data))

  defp merged(data, _prev, _merge?), do: {:ok, data}

  defp put_override(_project_id, _provider_id, _model, nil, prev) do
    if prev, do: Repo.delete!(prev)
    nil
  end

  defp put_override(project_id, provider_id, model, data, _prev) do
    row = %CatalogOverride{
      project_id: project_id,
      provider_id: provider_id,
      upstream_model: model,
      data: data,
      updated_at: DateTime.utc_now()
    }

    Repo.insert!(row,
      on_conflict: {:replace, [:data, :updated_at]},
      conflict_target: [:project_id, :provider_id, :upstream_model]
    )

    row
  end

  defp project(id) do
    case Tenancy.get_project(id) do
      nil -> {:error, Error.new(:not_found, "no project #{inspect(id)}")}
      p -> {:ok, p}
    end
  end

  defp provider_of(prj, provider_id) do
    case Ket.ID.decode(provider_id, "prv") != :error and Repo.get(ProviderRow, provider_id) do
      %ProviderRow{deleted_at: nil, org_id: org, project_id: pid} = row
      when org == prj.org_id and pid in [nil, prj.id] ->
        {:ok, row}

      _ ->
        {:error, Error.new(:not_found, "no provider #{inspect(provider_id)} in this project")}
    end
  end

  @doc """
  Imports `models` (`%{source_model => data}`, e.g. a models.dev provider's) as overrides of `provider_id` in the
  project, with `override/4`'s rules. Options: `keep_prefix` (default true; false drops a `vendor/` first segment
  from each id), `overwrite` (default false: a model the provider already has in the catalog is skipped),
  `dry_run` (default false: plan only). An id that repeats one already planned is skipped as `duplicate`, data that
  fails validation as `invalid`. Returns `%{added, overwritten, skipped, models: [%{upstream_model, source_model,
  status, existing, data}], replaced}` (`status` add | overwrite | skip | duplicate | invalid, `existing` the origin
  of the current row or nil; sorted by id; `replaced` the previous data of each override an overwrite replaced).
  """
  @spec import_models(String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def import_models(project_id, provider_id, models, opts \\ []) do
    with {:ok, prj} <- project(project_id),
         {:ok, row} <- provider_of(prj, provider_id) do
      existing = models(row, overrides(project_id))

      {planned, _} =
        models
        |> Enum.sort()
        |> Enum.map_reduce(MapSet.new(), &plan_import(&1, &2, existing, opts))

      planned = Enum.sort_by(planned, & &1.upstream_model)

      replaced =
        if Keyword.get(opts, :dry_run, false),
          do: %{},
          else: write_import(prj, provider_id, planned)

      count = &Enum.count(planned, fn m -> m.status in &1 end)

      {:ok,
       %{
         added: count.(["add"]),
         overwritten: count.(["overwrite"]),
         skipped: count.(["skip", "duplicate", "invalid"]),
         models: planned,
         replaced: replaced
       }}
    end
  end

  defp plan_import({src, data}, seen, existing, opts) do
    id = if Keyword.get(opts, :keep_prefix, true), do: src, else: unprefixed(src)
    status = import_status(id, data, seen, existing, Keyword.get(opts, :overwrite, false))

    {%{
       upstream_model: id,
       source_model: src,
       status: status,
       existing: origin_of(existing[id]),
       data: data
     }, MapSet.put(seen, id)}
  end

  defp origin_of(nil), do: nil
  defp origin_of(%{overridden: true}), do: "override"
  defp origin_of(%{origin: o}), do: o

  defp unprefixed(id) do
    case String.split(id, "/", parts: 2) do
      [_vendor, rest] when rest != "" -> rest
      _ -> id
    end
  end

  defp import_status(id, data, seen, existing, overwrite?) do
    cond do
      MapSet.member?(seen, id) -> "duplicate"
      valid_model(id) != :ok or not match?({:ok, %{}}, validate(data)) -> "invalid"
      not Map.has_key?(existing, id) -> "add"
      overwrite? -> "overwrite"
      true -> "skip"
    end
  end

  # returns the overrides it replaced: `%{upstream_model => previous data}` (for the audit row)
  defp write_import(prj, provider_id, planned) do
    now = DateTime.utc_now()
    over = for %{status: "overwrite", upstream_model: m} <- planned, do: m

    replaced =
      from(o in CatalogOverride,
        where:
          o.project_id == ^prj.id and o.provider_id == ^provider_id and o.upstream_model in ^over,
        select: {o.upstream_model, o.data}
      )
      |> Repo.all()
      |> Map.new()

    rows =
      for %{status: s, upstream_model: m, data: d} <- planned, s in ["add", "overwrite"] do
        %{
          project_id: prj.id,
          provider_id: provider_id,
          upstream_model: m,
          data: d,
          updated_at: now
        }
      end

    rows
    |> Enum.chunk_every(200)
    |> Enum.each(
      &Repo.insert_all(CatalogOverride, &1,
        on_conflict: {:replace, [:data, :updated_at]},
        conflict_target: [:project_id, :provider_id, :upstream_model]
      )
    )

    if rows != [], do: Repo.after_commit(fn -> Snapshot.flush(:all, prj.org_id) end)
    replaced
  end

  @doc false
  def valid_model(m) when is_binary(m) and byte_size(m) in 1..256 do
    if String.valid?(m) and not String.match?(m, ~r/[\x00-\x1f\x7f]/),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "upstream_model is printable text")}
  end

  def valid_model(_), do: {:error, Error.new(:invalid_input, "upstream_model is 1 to 256 bytes")}

  @doc "Validates override `data` (string or atom keys): `{:ok, string_keyed}`; nil passes as nil."
  @spec validate(map() | nil) :: {:ok, map() | nil} | {:error, Error.t()}
  def validate(nil), do: {:ok, nil}

  def validate(data) when is_map(data) do
    data = Map.new(data, fn {k, v} -> {to_string(k), v} end)

    bad =
      for {k, v} <- data, v != nil, msg = field_error(Map.get(@fields, k), v), do: {k, msg}

    cond do
      byte_size(:json.encode(data) |> IO.iodata_to_binary()) > @max_override_bytes ->
        {:error, Error.new(:invalid_input, "data is over #{@max_override_bytes} bytes")}

      bad != [] ->
        {:error,
         Error.new(:invalid_input, "invalid catalog fields", %{
           errors: Map.new(bad, fn {k, m} -> {k, [m]} end)
         })}

      true ->
        {:ok, data}
    end
  end

  def validate(_), do: {:error, Error.new(:invalid_input, "data is an object")}

  defp field_error(nil, _), do: "unknown field"
  defp field_error(:integer, v) when is_integer(v) and v >= 0, do: nil
  defp field_error(:integer, _), do: "a non-negative integer"
  defp field_error(:string, v) when is_binary(v) and byte_size(v) <= 200, do: nil
  defp field_error(:string, _), do: "a string of at most 200 bytes"
  defp field_error(:map, v) when is_map(v), do: nil
  defp field_error(:map, _), do: "an object"

  defp field_error({:enum, vs}, v),
    do: if(v in vs, do: nil, else: "one of #{Enum.join(vs, ", ")}")

  defp field_error({:list, vs}, v) when is_list(v) and length(v) <= 50 do
    if Enum.all?(v, &(is_binary(&1) and byte_size(&1) <= 64 and (vs == nil or &1 in vs))),
      do: nil,
      else: list_msg(vs)
  end

  defp field_error({:list, vs}, _), do: list_msg(vs)

  defp list_msg(nil), do: "a list of at most 50 strings"
  defp list_msg(vs), do: "a list of: #{Enum.join(vs, ", ")}"

  # --- sync -------------------------------------------------------------------------------------------------------

  @doc """
  Pulls OpenRouter's public models list (`config :ket, Ket.AI, catalog_sync_url:`, default
  `#{@sync_url}`) through `Ket.Egress`, normalizes it (`Ket.AI.Catalog.OpenRouter`) and stores a new
  `ai_catalog_entries` version for each model whose data changed (and a `removed` marker for each model no longer
  listed). Refused while `KET_AI_CATALOG_SYNC=false`. Returns `%{source, models, changed, removed}`.
  """
  @spec sync(keyword()) :: {:ok, map()} | {:error, Error.t()}
  def sync(opts \\ []) do
    with {:ok, models} <- fetch_sync(opts), do: store(@sync_source, models)
  end

  @doc "The fetch half of `sync/1` (no DB writes): `{:ok, %{model => data}}`."
  @spec fetch_sync(keyword()) :: {:ok, map()} | {:error, Error.t()}
  def fetch_sync(opts \\ []) do
    if sync_enabled?(),
      do: fetch(Keyword.get(opts, :url, config()[:catalog_sync_url] || @sync_url)),
      else:
        {:error,
         Error.new(
           :invalid_input,
           "catalog sync is off on this install (KET_AI_CATALOG_SYNC=false)"
         )}
  end

  defp fetch(url) do
    result =
      Ket.Egress.request("GET", url, [{"accept", "application/json"}], "",
        timeout: 60_000,
        max_body: 64 * 1024 * 1024,
        allow_private: true,
        allow_hosts: Keyword.get(config(), :allow_hosts, [])
      )

    with {:ok, %{status: 200, body: body}} <- result,
         {:ok, doc} <- Jason.decode(body),
         {:ok, models} when map_size(models) > 0 <- OpenRouter.parse(doc) do
      {:ok, models}
    else
      {:ok, %{status: s}} ->
        {:error, Error.new(:upstream_error, "the catalog source answered #{s}")}

      {:ok, %{}} ->
        {:error, Error.new(:upstream_error, "the catalog source listed no models")}

      {:error, %Jason.DecodeError{}} ->
        {:error, Error.new(:upstream_error, "the catalog source sent invalid JSON")}

      {:error, :bad_shape} ->
        {:error, Error.new(:upstream_error, "the catalog source sent no data list")}

      {:error, reason} ->
        {:error,
         Error.new(:upstream_error, "the catalog source is unreachable (#{inspect(reason)})")}
    end
  end

  @doc """
  The store half of `sync/1`: writes the changed rows of `models` (`%{model => data}`) under `source` (the
  OpenRouter sync uses `"openrouter"`); after commit reloads the base catalog and tells the other nodes.
  """
  @spec store(String.t(), map()) :: {:ok, map()}
  def store(source, models) do
    now = DateTime.utc_now()

    {:ok, current} = synced_current()
    current = for r <- current, r.source == source, into: %{}, do: {r.upstream_model, r.data}

    changed =
      for {m, d} <- models, Map.get(current, m) != d, do: row(source, m, d, now)

    listed = for {m, d} <- current, d["removed"] != true, do: m

    # a list under half the current one looks truncated: keep the models it omits until a full list arrives
    removed =
      if map_size(models) * 2 < length(listed),
        do: [],
        else:
          for(
            m <- listed,
            not Map.has_key?(models, m),
            do: row(source, m, %{"removed" => true}, now)
          )

    rows = changed ++ removed

    write = fn ->
      rows |> Enum.chunk_every(200) |> Enum.each(&Repo.insert_all(CatalogEntry, &1))

      Repo.after_commit(fn ->
        reload()
        Phoenix.PubSub.broadcast(Ket.PubSub, Providers.topic(), :ai_catalog_changed)
        Snapshot.flush(:all, nil)
      end)

      {:ok, length(rows)}
    end

    {:ok, _} = if(Repo.in_transaction?(), do: write.(), else: Repo.transact_write(write))

    {:ok,
     %{
       source: source,
       models: map_size(models),
       changed: length(changed),
       removed: length(removed)
     }}
  end

  defp row(source, m, d, now),
    do: %{source: source, upstream_model: m, effective_from: now, data: d, inserted_at: now}
end

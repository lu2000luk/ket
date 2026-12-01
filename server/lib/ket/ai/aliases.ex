defmodule Ket.AI.Aliases do
  @moduledoc """
  Model aliases (04 §6.2): a project-level definition (`Ket.AI.ModelAlias`: slug, kind, descriptions, `requires`,
  `default_params`, tags) plus one mapping per environment (`Ket.AI.AliasMapping`: targets, strategy, retry,
  timeouts, sticky, response cache, client-abort action). There are no env-only aliases.

  Reserved aliases: every project has `default` (used when a request names no model), `ket.decider` (kind
  `decision`, §7.5), the agent's `ket.agent.smart`, `ket.agent.fast` and `ket.agent.small` (07 §5.2, defaults in
  `Ket.AI.AgentModels`) and `ket.judge` (kind `chat`: the satisfaction judge, §13.3, and the eval judge of `llm_judge` evaluators, §15.3, #168). Until first written they are virtual (listed, resolvable, not stored); `update/3` and
  `set_targets/3` store them. They cannot be deleted or renamed, and the whole `ket.` prefix is refused for
  customer aliases (`invalid_input`, `details.reason = "reserved_alias"`).

  Targets are checked against the environment's effective providers (§4.1: a disabled provider cannot be picked)
  and the catalog (`Ket.AI.Catalog`): the target's kind must be the alias kind (a `decision` alias also takes chat
  models with `json_schema`, owner ruling), its adapter must serve that kind (`Ket.AI.Adapter.formats/3`) and the
  catalog row must have every `requires` capability. A model the catalog does not know passes with a warning.

  Changes flush the hot-path snapshot after commit; `Ket.AI.Snapshot` resolves aliases from it.
  """
  import Ecto.Query

  alias Ket.AI.{
    Adapter,
    AliasMapping,
    Catalog,
    ModelAlias,
    Providers,
    SemanticCache,
    Snapshot,
    Transforms
  }

  alias Ket.{Error, Repo, Tenancy}

  # descriptions are shown in the dashboard: one short user-facing sentence, no plan references
  @reserved %{
    "default" => {:chat, "Used by requests that name no model."},
    "ket.agent.smart" =>
      {:chat,
       "The agent's Smart mode; unmapped, the first connected provider's default model (Anthropic, OpenAI, Gemini, then OpenRouter)."},
    "ket.agent.fast" =>
      {:chat, "The agent's Fast mode; unmapped, the first connected provider's default model."},
    "ket.agent.small" =>
      {:chat,
       "Writes the agent's run titles and summaries; unmapped, Anthropic's Haiku or else the Fast mode's model."},
    "ket.decider" =>
      {:decision,
       "Makes smartDecide and ket.auto choices; unmapped, the cheapest model with structured output among this environment's providers."},
    "ket.judge" =>
      {:chat,
       "Scores satisfaction samples and LLM-judge evaluators; unmapped, the cheapest model with structured output."}
  }
  @slug ~r/\A[A-Za-z0-9][A-Za-z0-9_.\-]{0,127}\z/
  @strategies ~w(priority_weighted lowest_cost lowest_latency balanced)
  @retry_on ~w(rate_limited upstream_error upstream_timeout context_length_exceeded no_healthy_target)
  @max_targets 50
  @max_params_bytes 16_384
  # params Ket owns: an alias may not change the model or the transport
  @fixed_params ~w(model stream)

  @type view :: %{alias: ModelAlias.t(), mappings: [AliasMapping.t()]}

  @doc "The reserved slugs."
  def reserved, do: Map.keys(@reserved)

  # --- reads ------------------------------------------------------------------------------------------------------

  @doc """
  A page of the project's aliases by slug (reserved ones included), each with its env mappings, and the count of
  matches; `opts[:q]` searches slug, description and tags, `opts[:kind]` narrows to one kind.
  """
  @spec list(String.t(), keyword()) ::
          {:ok, {[view()], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def list(project_id, opts) do
    rows =
      for a <- definitions(project_id),
          opts[:kind] in [nil, to_string(a.kind)],
          Repo.Page.matches?(opts[:q], [a.slug, a.description | a.tags || []]),
          do: a

    with {:ok, {page, next}} <- Repo.Page.list(rows, & &1.slug, opts[:limit], opts[:after]) do
      maps = mappings(Enum.map(page, & &1.id))

      {:ok,
       {Enum.map(page, &%{alias: &1, mappings: Map.get(maps, &1.id, [])}), next, length(rows)}}
    end
  end

  @doc "One alias by `mdl_` id or slug, with its env mappings."
  @spec get(String.t(), String.t()) :: {:ok, view()} | {:error, Error.t()}
  def get(project_id, ref) do
    with {:ok, a} <- find(project_id, ref),
         do: {:ok, %{alias: a, mappings: Map.get(mappings([a.id]), a.id, [])}}
  end

  defp definitions(project_id) do
    rows =
      Repo.all(from(a in ModelAlias, where: a.project_id == ^project_id and is_nil(a.deleted_at)))

    have = MapSet.new(rows, & &1.slug)

    rows ++
      for {slug, _} <- @reserved, not MapSet.member?(have, slug), do: virtual(project_id, slug)
  end

  defp virtual(project_id, slug) do
    {kind, desc} = Map.fetch!(@reserved, slug)
    %ModelAlias{project_id: project_id, slug: slug, kind: kind, description: desc}
  end

  defp find(project_id, "mdl_" <> _ = id) do
    case Ket.ID.decode(id, "mdl") != :error and
           Repo.one(
             from(a in ModelAlias,
               where: a.id == ^id and a.project_id == ^project_id and is_nil(a.deleted_at)
             )
           ) do
      r when r in [nil, false] ->
        {:error, Error.new(:not_found, "no alias #{inspect(id)} in this project")}

      a ->
        {:ok, a}
    end
  end

  defp find(project_id, slug) when is_binary(slug) do
    q =
      from(a in ModelAlias,
        where: a.project_id == ^project_id and a.slug == ^slug and is_nil(a.deleted_at)
      )

    case {Repo.one(q), Map.has_key?(@reserved, slug)} do
      {nil, true} -> {:ok, virtual(project_id, slug)}
      {nil, false} -> {:error, Error.new(:not_found, "no alias #{inspect(slug)} in this project")}
      {a, _} -> {:ok, a}
    end
  end

  defp find(_project_id, _), do: {:error, Error.new(:invalid_input, "alias is an id or a slug")}

  defp mappings([]), do: %{}

  defp mappings(ids) do
    ids = Enum.reject(ids, &is_nil/1)

    from(m in AliasMapping, where: m.alias_id in ^ids, order_by: [asc: m.env_id])
    |> Repo.all()
    |> Enum.group_by(& &1.alias_id)
  end

  # --- definition writes ------------------------------------------------------------------------------------------

  @doc """
  Creates an alias in the project. `attrs`: `slug` (`[A-Za-z0-9][A-Za-z0-9_.-]{0,127}`, not `ket.*`), `kind`
  (default chat), `description`, `usage_description` (≤ 500 chars), `requires`, `default_params`, `tags`.
  """
  @spec create(String.t(), map()) :: {:ok, view()} | {:error, term()}
  def create(project_id, attrs) do
    attrs = stringify(attrs)

    with :ok <- slug(attrs["slug"]),
         {:ok, fields} <- definition(attrs, :chat) do
      tx(fn -> insert_alias(project_id, attrs["slug"], fields) end)
    end
  end

  defp insert_alias(project_id, slug, fields) do
    with {:ok, a} <-
           %ModelAlias{project_id: project_id, slug: slug}
           |> Ecto.Changeset.change(fields)
           |> Ecto.Changeset.unique_constraint([:project_id, :slug])
           |> Repo.insert() do
      changed(project_id)
      {:ok, %{alias: a, mappings: []}}
    end
  end

  @doc """
  Updates an alias's definition (`slug` except on reserved ones, `kind`, `description`, `usage_description`,
  `requires`, `default_params`, `tags`). A kind or `requires` change rechecks every env mapping's targets. Returns
  the view and the audit changes.
  """
  @spec update(String.t(), String.t(), map()) :: {:ok, view(), map()} | {:error, term()}
  def update(project_id, ref, attrs) do
    attrs = stringify(attrs)

    tx(fn ->
      with {:ok, a} <- find(project_id, ref),
           :ok <- rename(a, attrs["slug"]),
           :ok <- rekind(a, attrs["kind"]),
           {:ok, fields} <- definition(attrs, a.kind),
           {:ok, a} <- stored(a),
           fields = put_slug(fields, attrs["slug"]),
           next = struct(a, fields),
           :ok <- recheck(next),
           {:ok, updated} <-
             a
             |> Ecto.Changeset.change(fields)
             |> Ecto.Changeset.unique_constraint([:project_id, :slug])
             |> Repo.update() do
        changed(project_id)

        {:ok,
         {%{alias: updated, mappings: Map.get(mappings([updated.id]), updated.id, [])},
          definition_changes(a, updated)}}
      end
    end)
    |> case do
      {:ok, {view, changes}} -> {:ok, view, changes}
      e -> e
    end
  end

  defp put_slug(fields, nil), do: fields
  defp put_slug(fields, slug), do: Map.put(fields, :slug, slug)

  @definition_fields [
    :slug,
    :kind,
    :description,
    :usage_description,
    :requires,
    :default_params,
    :tags
  ]

  defp definition_changes(a, updated) do
    for f <- @definition_fields,
        Map.get(a, f) != Map.get(updated, f),
        into: %{},
        do: {f, [Map.get(a, f), Map.get(updated, f)]}
  end

  defp rename(_a, nil), do: :ok
  defp rename(%{slug: s}, s), do: :ok

  defp rename(%{slug: s}, _new) when is_map_key(@reserved, s),
    do: {:error, reserved_error("alias #{s} is reserved and cannot be renamed")}

  defp rename(_a, new), do: slug(new)

  defp rekind(%{slug: s, kind: k}, new) when is_map_key(@reserved, s) and new != nil do
    if to_string(k) == to_string(new),
      do: :ok,
      else: {:error, reserved_error("alias #{s} is reserved and its kind cannot be changed")}
  end

  defp rekind(_a, _new), do: :ok

  @doc "Soft-deletes an alias and drops its env mappings (reserved aliases cannot be deleted)."
  @spec delete(String.t(), String.t()) :: {:ok, view()} | {:error, Error.t()}
  def delete(project_id, ref) do
    tx(fn ->
      with {:ok, a} <- find(project_id, ref),
           :ok <- deletable(a) do
        maps = Map.get(mappings([a.id]), a.id, [])

        Repo.update_all(from(r in ModelAlias, where: r.id == ^a.id),
          set: [deleted_at: DateTime.utc_now()]
        )

        Repo.delete_all(from(m in AliasMapping, where: m.alias_id == ^a.id))
        changed(project_id)
        {:ok, %{alias: a, mappings: maps}}
      end
    end)
  end

  defp deletable(%{slug: s}) when is_map_key(@reserved, s),
    do: {:error, reserved_error("alias #{s} is reserved and cannot be deleted")}

  defp deletable(_), do: :ok

  # a virtual reserved alias becomes a row on its first write
  defp stored(%ModelAlias{id: nil} = a), do: Repo.insert(a)
  defp stored(a), do: {:ok, a}

  defp slug(s) when is_binary(s) do
    cond do
      not Regex.match?(@slug, s) ->
        {:error,
         Error.new(
           :invalid_input,
           "slug is 1 to 128 of [A-Za-z0-9_.-], starting with a letter or digit"
         )}

      String.starts_with?(s, "ket.") ->
        {:error, reserved_error("the ket. prefix is reserved for Ket's aliases")}

      true ->
        :ok
    end
  end

  defp slug(_), do: {:error, Error.new(:invalid_input, "slug is required")}

  defp reserved_error(msg), do: Error.new(:invalid_input, msg, %{reason: "reserved_alias"})

  defp definition(attrs, default_kind) do
    with {:ok, kind} <- kind(Map.get(attrs, "kind"), default_kind),
         :ok <- text(attrs, "description", 2000),
         :ok <- text(attrs, "usage_description", 500),
         :ok <- requires(attrs["requires"]),
         :ok <- params(attrs["default_params"], "default_params"),
         :ok <- tags(attrs["tags"]) do
      fields =
        attrs
        |> Map.take(~w(description usage_description requires default_params tags))
        |> Map.new(fn {k, v} -> {String.to_existing_atom(k), v} end)
        |> Map.put(:kind, kind)

      {:ok, fields}
    end
  end

  defp kind(nil, default), do: {:ok, default}

  defp kind(k, _) do
    if to_string(k) in Catalog.kinds(),
      do: {:ok, Catalog.kind(%{"kind" => to_string(k)})},
      else:
        {:error, Error.new(:invalid_input, "kind is one of #{Enum.join(Catalog.kinds(), ", ")}")}
  end

  defp text(attrs, f, max) do
    case attrs[f] do
      nil -> :ok
      v when is_binary(v) -> if String.length(v) <= max, do: :ok, else: too_long(f, max)
      _ -> {:error, Error.new(:invalid_input, "#{f} is a string")}
    end
  end

  defp too_long(f, max),
    do: {:error, Error.new(:invalid_input, "#{f} is at most #{max} characters")}

  defp requires(nil), do: :ok

  defp requires(l) when is_list(l) do
    case Enum.reject(l, &(is_binary(&1) and &1 in Catalog.capabilities())) do
      [] ->
        :ok

      bad ->
        {:error,
         Error.new(:invalid_input, "requires: unknown capabilities #{inspect(bad)}", %{
           capabilities: Catalog.capabilities()
         })}
    end
  end

  defp requires(_), do: {:error, Error.new(:invalid_input, "requires is a list of capabilities")}

  defp params(nil, _f), do: :ok

  defp params(m, f) when is_map(m) do
    cond do
      Enum.any?(Map.keys(m), &(to_string(&1) in @fixed_params)) ->
        {:error,
         Error.new(:invalid_input, "#{f} may not set #{Enum.join(@fixed_params, " or ")}")}

      byte_size(IO.iodata_to_binary(:json.encode(m))) > @max_params_bytes ->
        {:error, Error.new(:invalid_input, "#{f} is over #{@max_params_bytes} bytes")}

      # `transforms` is the per-alias default of 04 §25.3
      true ->
        Transforms.validate(m["transforms"] || m[:transforms])
    end
  end

  defp params(_, f), do: {:error, Error.new(:invalid_input, "#{f} is an object")}

  defp tags(nil), do: :ok

  defp tags(l) when is_list(l) and length(l) <= 20 do
    if Enum.all?(l, &(is_binary(&1) and byte_size(&1) in 1..64)),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "tags are strings of 1 to 64 bytes")}
  end

  defp tags(_), do: {:error, Error.new(:invalid_input, "tags is a list of at most 20 strings")}

  # a kind or requires change must keep every env mapping valid
  defp recheck(%{id: nil}), do: :ok

  defp recheck(a) do
    Enum.reduce_while(Map.get(mappings([a.id]), a.id, []), :ok, fn m, :ok ->
      case check_targets(m.env_id, a, m.targets) do
        {:ok, _, _} ->
          {:cont, :ok}

        {:error, e} ->
          {:halt,
           {:error,
            %{
              e
              | message: "environment #{m.env_id} mapping: #{e.message} (set its targets first)"
            }}}
      end
    end)
  end

  # --- env mapping ------------------------------------------------------------------------------------------------

  @doc """
  Sets the alias's mapping in `env_id` (04 §6.2). `attrs`: `targets` (required; `[]` removes the mapping), each
  `{provider_id, upstream_model, weight 0–1000 (100), priority ≥ 0 (0 = first tier), params_override, max_rpm,
  forward_provider_prefs}`; `strategy`; `retry` `{max_attempts 1–10, retry_on, per_attempt_timeout_ms,
  ttfb_timeout_ms}`; `total_timeout_ms`; `sticky`; `response_cache` `{enabled, ttl_s, semantic}` (`semantic`:
  `Ket.AI.SemanticCache.validate/1`); `on_client_abort`
  (`cancel` | `drain` | `%{when: KEX}`). Omitted settings keep their stored (or default) values. Returns
  `{mapping_or_nil, previous_or_nil, warnings}`.
  """
  @spec set_targets(String.t(), String.t(), map()) ::
          {:ok, {AliasMapping.t() | nil, AliasMapping.t() | nil, [String.t()]}} | {:error, term()}
  def set_targets(env_id, ref, attrs) do
    attrs = stringify(attrs)

    with {:ok, env} <- env(env_id) do
      tx(fn -> set_mapping(env, env_id, ref, attrs) end)
    end
  end

  defp set_mapping(env, env_id, ref, attrs) do
    with {:ok, a} <- find(env.project_id, ref),
         {:ok, a} <- stored(a) do
      prev = Repo.get_by(AliasMapping, alias_id: a.id, env_id: env_id)
      write_mapping(env, a, prev, attrs)
    end
  end

  defp write_mapping(env, _a, prev, %{"targets" => []}) do
    if prev, do: Repo.delete!(prev)
    mapping_changed(env.id)
    {:ok, {nil, prev, []}}
  end

  defp write_mapping(env, a, prev, %{"targets" => targets} = attrs) when is_list(targets) do
    base = prev || %AliasMapping{alias_id: a.id, env_id: env.id}

    with {:ok, targets, warnings} <- check_targets(env.id, a, targets),
         {:ok, settings} <- settings(attrs) do
      row = struct(base, Map.merge(settings, %{targets: targets, updated_at: DateTime.utc_now()}))

      Repo.insert!(row,
        on_conflict:
          {:replace,
           [
             :targets,
             :strategy,
             :retry,
             :total_timeout_ms,
             :sticky,
             :response_cache,
             :on_client_abort,
             :on_client_abort_when,
             :updated_at
           ]},
        conflict_target: [:alias_id, :env_id]
      )

      mapping_changed(env.id)
      {:ok, {row, prev, warnings}}
    end
  end

  defp write_mapping(_env, _a, _prev, _attrs),
    do:
      {:error, Error.new(:invalid_input, "targets is a list (an empty list removes the mapping)")}

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)}")}
      e -> {:ok, e}
    end
  end

  defp settings(attrs) do
    with {:ok, s1} <- strategy(attrs["strategy"]),
         {:ok, s2} <- retry(attrs["retry"]),
         {:ok, s3} <- total_timeout(attrs["total_timeout_ms"]),
         {:ok, s4} <- sticky(attrs["sticky"]),
         {:ok, s5} <- response_cache(attrs["response_cache"]),
         {:ok, s6} <- abort(attrs["on_client_abort"]) do
      {:ok, Enum.reduce([s1, s2, s3, s4, s5, s6], %{}, &Map.merge/2)}
    end
  end

  defp strategy(nil), do: {:ok, %{}}

  defp strategy(s) do
    if to_string(s) in @strategies,
      do: {:ok, %{strategy: String.to_existing_atom(to_string(s))}},
      else: bad("strategy is one of #{Enum.join(@strategies, ", ")}")
  end

  defp retry(nil), do: {:ok, %{}}

  defp retry(r) when is_map(r) do
    r = stringify(r)
    checks = retry_checks()

    case Map.keys(r) -- Enum.map(checks, &elem(&1, 0)) do
      [] -> retry_values(r, checks)
      extra -> bad("retry has unknown fields #{Enum.join(extra, ", ")}")
    end
  end

  defp retry(_), do: bad("retry is an object")

  # {field, valid?, what it must be}
  defp retry_checks do
    [
      {"max_attempts", &(is_integer(&1) and &1 in 1..10), "an integer 1 to 10"},
      {"retry_on", &(is_list(&1) and &1 -- @retry_on == []),
       "a list of #{Enum.join(@retry_on, ", ")}"},
      {"per_attempt_timeout_ms", &(is_integer(&1) and &1 in 100..3_600_000),
       "an integer 100 to 3600000"},
      {"ttfb_timeout_ms", &(is_integer(&1) and &1 in 100..3_600_000), "an integer 100 to 3600000"}
    ]
  end

  defp retry_values(r, checks) do
    case Enum.find(checks, fn {k, ok?, _} -> Map.has_key?(r, k) and not ok?.(r[k]) end) do
      nil -> {:ok, %{retry: r}}
      {k, _, msg} -> bad("retry.#{k} is #{msg}")
    end
  end

  defp total_timeout(nil), do: {:ok, %{}}

  defp total_timeout(ms) when is_integer(ms) and ms in 1_000..3_600_000,
    do: {:ok, %{total_timeout_ms: ms}}

  defp total_timeout(_), do: bad("total_timeout_ms is an integer 1000 to 3600000")

  defp sticky(nil), do: {:ok, %{}}
  defp sticky(b) when is_boolean(b), do: {:ok, %{sticky: b}}
  defp sticky(_), do: bad("sticky is a boolean")

  defp response_cache(nil), do: {:ok, %{}}

  defp response_cache(c) when is_map(c) do
    c = stringify(c)

    c = if Map.has_key?(c, "semantic"), do: Map.update!(c, "semantic", &stringify/1), else: c

    semantic =
      if Map.has_key?(c, "semantic"), do: SemanticCache.validate(c["semantic"]), else: {:ok, nil}

    cond do
      Map.keys(c) -- ["enabled", "ttl_s", "semantic"] != [] ->
        bad("response_cache takes enabled, ttl_s and semantic")

      not is_boolean(Map.get(c, "enabled", false)) ->
        bad("response_cache.enabled is a boolean")

      Map.get(c, "ttl_s", 1) not in 1..2_592_000 ->
        bad("response_cache.ttl_s is 1 to 2592000")

      match?({:error, _}, semantic) ->
        bad(elem(semantic, 1))

      true ->
        {:ok, %{response_cache: c}}
    end
  end

  defp response_cache(_), do: bad("response_cache is an object")

  defp abort(nil), do: {:ok, %{}}

  defp abort(a) when a in ["cancel", :cancel],
    do: {:ok, %{on_client_abort: :cancel, on_client_abort_when: nil}}

  defp abort(a) when a in ["drain", :drain],
    do: {:ok, %{on_client_abort: :drain, on_client_abort_when: nil}}

  defp abort(%{} = a) do
    case stringify(a) do
      %{"when" => w} = m when map_size(m) == 1 and is_binary(w) and byte_size(w) in 1..4096 ->
        # shortcut: the KEX is stored and evaluated as cancel until §3.6's abort-time evaluation lands (#80)
        {:ok, %{on_client_abort: :cancel, on_client_abort_when: w}}

      _ ->
        bad("on_client_abort is cancel, drain or {when: <KEX of at most 4096 bytes>}")
    end
  end

  defp abort(_), do: bad("on_client_abort is cancel, drain or {when: <KEX>}")

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}

  # --- target checks ----------------------------------------------------------------------------------------------

  @doc false
  # `{:ok, normalized_targets, warnings}` against env_id's effective providers and the catalog
  def check_targets(_env_id, _a, targets)
      when is_list(targets) and length(targets) > @max_targets,
      do: bad("at most #{@max_targets} targets")

  def check_targets(env_id, a, targets) when is_list(targets) do
    providers = Map.new(Providers.effective(env_id), &{&1.id, &1})
    overrides = Catalog.overrides(a.project_id)

    targets
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], []}, fn {t, i}, {:ok, acc, warns} ->
      case target(stringify(t), i, a, providers, overrides) do
        {:ok, t, w} -> {:cont, {:ok, [t | acc], warns ++ w}}
        {:error, msg} -> {:halt, bad("targets[#{i}]: #{msg}")}
      end
    end)
    |> case do
      {:ok, ts, warns} -> {:ok, Enum.reverse(ts), warns}
      e -> e
    end
  end

  def check_targets(_env_id, _a, _), do: bad("targets is a list")

  defp target(t, i, a, providers, overrides) do
    pid = t["provider_id"]
    model = t["upstream_model"]
    p = if is_binary(pid), do: Map.get(providers, pid)

    with true <- p != nil || "no provider #{inspect(pid)} in this environment",
         true <- p.unusable_reason != "disabled" || "provider #{p.slug} is disabled",
         :ok <- model_ok(model),
         entry = Catalog.entry(p, model, overrides),
         {:ok, serve_kind} <- kind_ok(a.kind, entry),
         true <-
           serves?(p, serve_kind, model, entry) ||
             "#{p.slug} (#{p.api_type}) does not serve #{serve_kind} models",
         :ok <- requires_ok(a.requires || [], entry),
         {:ok, fields} <- target_fields(t) do
      warns =
        if(entry == nil,
          do: [
            "targets[#{i}]: #{p.slug}/#{model} is not in the catalog: kind and capabilities unchecked, cost unknown (ai_catalog.override declares it)"
          ],
          else: []
        ) ++
          if(p.usable or p.unusable_reason == "disabled",
            do: [],
            else: ["targets[#{i}]: provider #{p.slug} cannot serve yet: #{p.unusable_reason}"]
          )

      {:ok, Map.merge(fields, %{"provider_id" => pid, "upstream_model" => model}), warns}
    else
      msg when is_binary(msg) -> {:error, msg}
      {:error, msg} -> {:error, msg}
    end
  end

  defp model_ok(m) do
    case Catalog.valid_model(m) do
      :ok -> :ok
      {:error, e} -> {:error, e.message}
    end
  end

  # a decision alias also takes chat models with structured output (owner ruling, Milestone D)
  defp kind_ok(kind, nil), do: {:ok, kind}

  defp kind_ok(kind, %{data: d}) do
    k = Catalog.kind(d)

    cond do
      k == kind ->
        {:ok, kind}

      kind == :decision and k == :chat and "json_schema" in (d["capabilities"] || []) ->
        {:ok, :chat}

      kind == :decision and k == :chat ->
        {:error, "a decision alias needs a chat model with json_schema"}

      true ->
        {:error, "the catalog lists this model as #{k}, the alias is #{kind}"}
    end
  end

  # custom providers serve what their conversion script serves (#139)
  defp serves?(p, kind, model, entry) do
    data = entry && entry.data

    case Adapter.module(p) do
      {:ok, _} ->
        Adapter.formats(p, kind, model, data) != [] or
          (kind == :decision and Adapter.formats(p, :chat, model, data) != [])

      :error ->
        true
    end
  end

  defp requires_ok(_req, nil), do: :ok

  defp requires_ok(req, %{data: d}) do
    case req -- (d["capabilities"] || []) do
      [] -> :ok
      missing -> {:error, "the model lacks required capabilities #{Enum.join(missing, ", ")}"}
    end
  end

  defp target_fields(t) do
    extra =
      Map.keys(t) --
        ~w(provider_id upstream_model weight priority params_override max_rpm forward_provider_prefs)

    cond do
      extra != [] ->
        {:error, "unknown fields #{Enum.join(extra, ", ")}"}

      Map.get(t, "weight", 100) not in 0..1000 ->
        {:error, "weight is an integer 0 to 1000"}

      Map.get(t, "priority", 0) not in 0..100 ->
        {:error, "priority is an integer 0 to 100"}

      (t["max_rpm"] || 1) not in 1..10_000_000 ->
        {:error, "max_rpm is a positive integer"}

      not is_boolean(Map.get(t, "forward_provider_prefs", false)) ->
        {:error, "forward_provider_prefs is a boolean"}

      true ->
        params_fields(t)
    end
  end

  defp params_fields(t) do
    case params(t["params_override"], "params_override") do
      :ok ->
        {:ok,
         %{
           "weight" => Map.get(t, "weight", 100),
           "priority" => Map.get(t, "priority", 0),
           "params_override" => t["params_override"] || %{},
           "max_rpm" => t["max_rpm"],
           "forward_provider_prefs" => Map.get(t, "forward_provider_prefs", false)
         }}

      {:error, e} ->
        {:error, e.message}
    end
  end

  # --- hot path ---------------------------------------------------------------------------------------------------

  @doc """
  The aliases of `project_id` compiled for `env_id` (read by `Ket.AI.Snapshot`): `%{slug => %{id, slug, kind,
  requires, default_params, usage_description, tags, mapping}}`, `mapping` nil when the alias has no targets there.
  """
  @spec compiled(String.t(), String.t()) :: %{String.t() => map()}
  def compiled(project_id, env_id) do
    defs = definitions(project_id)
    ids = defs |> Enum.map(& &1.id) |> Enum.reject(&is_nil/1)

    maps =
      from(m in AliasMapping, where: m.env_id == ^env_id and m.alias_id in ^ids)
      |> Repo.all()
      |> Map.new(&{&1.alias_id, &1})

    Map.new(defs, fn a ->
      {a.slug,
       %{
         id: a.id,
         slug: a.slug,
         kind: a.kind,
         requires: a.requires || [],
         default_params: a.default_params || %{},
         usage_description: a.usage_description,
         tags: a.tags || [],
         mapping: a.id && Map.get(maps, a.id)
       }}
    end)
  end

  # --- helpers ----------------------------------------------------------------------------------------------------

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp changed(project_id) do
    org_id = with %{org_id: o} <- Tenancy.get_project(project_id), do: o
    Repo.after_commit(fn -> Snapshot.flush(:all, org_id) end)
  end

  defp mapping_changed(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)
end

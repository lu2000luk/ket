defmodule Ket.Flags.Check do
  @moduledoc """
  Save-time validation of flag definitions and environment states (05 §2.1, §4.1–§4.4, §9, R-14). Pure: the caller
  passes what it needs to know about other flags. Fails on the first problem with an `invalid_input` `%Ket.Error{}`
  whose `details.errors` is `[%{path, message}]` (a KEX error adds `line`, `col`, `hint`). Nested JSON is
  string-keyed. Rules are compiled to KIR here (`Ket.Flags.Expr`).
  """

  alias Ket.Error
  alias Ket.Flags.{Expr, Schema}

  @types ~w(boolean string number integer enum json branch)
  @key ~r/\A[a-z0-9][a-z0-9_.-]{0,99}\z/
  # variant keys, enum members, rule ids and salts
  @name ~r/\A[A-Za-z0-9_.-]{1,64}\z/
  @attr ~r/\A[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z0-9_-]+)+\z/
  @max_safe 9_007_199_254_740_991
  @max_value_bytes 32_768
  @max_rules 100
  @max_targets 1000
  @max_prereqs 10
  @max_depth 5
  # R-15 branch flags: scope selectors `<script-glob>` or `<script-glob>#<hook-glob>` (glob `*` only; the hook part
  # may hold spaces: `http.route:GET /pay`)
  @selector ~r/\A[a-z0-9_*-]{1,63}(#[^\x00-\x1f\x7f#]{1,200})?\z/
  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,62}\z/
  @branch ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]{0,199}\z/
  @max_scope 50
  @full 100_000
  @variant_keys ~w(key value name description)
  @rule_keys ~w(id expr serve rollout split salt policy name description)
  # compiled output of a rule as get/list return it; recompiled from `expr`
  @derived_keys ~w(kir locality regex cohorts)

  @bool_variants [%{"key" => "off", "value" => false}, %{"key" => "on", "value" => true}]

  @def_defaults %{
    key: nil,
    name: nil,
    description: nil,
    value_type: nil,
    variants: nil,
    value_schema: nil,
    enum_values: nil,
    lifecycle: :temporary,
    owner_member_id: nil,
    tags: [],
    expires_on: nil,
    client_visible: true,
    branch_scope: nil,
    branch_priority: nil
  }

  @state_bools [
    :enabled,
    :track_exposures,
    :hook_enabled,
    :allow_user_overrides,
    :allow_script_control
  ]
  @state_fields [
    :off_variant,
    :default_serve,
    :rules,
    :targets,
    :prerequisites,
    :bucket_by | @state_bools
  ]

  @doc "Definition fields a caller may set (`value_type` only at create)."
  def def_fields, do: Map.keys(@def_defaults)

  @doc "State fields a caller may set."
  def state_fields, do: @state_fields

  # --- definition ---------------------------------------------------------------------------------------------

  # R-15: branch flags are never client-visible, so that is their default
  defp branch_default(%{value_type: "branch"} = d, attrs, nil)
       when not is_map_key(attrs, :client_visible),
       do: %{d | client_visible: false}

  defp branch_default(d, _attrs, _base), do: d

  @doc "Validates `attrs` over `base` (a `Ket.Flags.Flag`, or nil at create); returns the full definition map."
  @spec definition(map(), struct() | nil) :: {:ok, map()} | {:error, Error.t()}
  def definition(attrs, base) do
    d = if base, do: Map.take(base, def_fields()), else: @def_defaults
    d = Map.merge(d, json(Map.take(attrs, def_fields())))

    d =
      branch_default(
        %{d | value_type: str(d.value_type), lifecycle: str(d.lifecycle)},
        attrs,
        base
      )

    with :ok <-
           check(
             base == nil or d.value_type == to_string(base.value_type),
             "value_type",
             "cannot change"
           ),
         :ok <-
           check(
             is_binary(d.key) and d.key =~ @key,
             "key",
             "must match [a-z0-9][a-z0-9_.-]{0,99}"
           ),
         :ok <- text(d.name, "name", 1, 200),
         :ok <- optional_text(d.description, "description", 1000),
         :ok <-
           check(
             d.value_type in @types,
             "value_type",
             "must be one of #{Enum.join(@types, ", ")}"
           ),
         :ok <-
           check(
             d.lifecycle in ~w(temporary permanent),
             "lifecycle",
             "must be temporary or permanent"
           ),
         :ok <- enum_values(d.value_type, d.enum_values),
         :ok <-
           check(
             d.value_schema == nil or (d.value_type == "json" and is_map(d.value_schema)),
             "value_schema",
             "is a JSON Schema object, json flags only"
           ),
         :ok <- schema(d.value_schema),
         :ok <- tags(d.tags),
         :ok <- check(is_boolean(d.client_visible), "client_visible", "must be a boolean"),
         :ok <- branch_definition(d),
         {:ok, expires_on} <- date(d.expires_on),
         {:ok, variants} <- variants(d.variants || default_variants(d.value_type), d),
         :ok <- schema_values(d.value_schema, variants) do
      {:ok,
       %{
         d
         | value_type: String.to_existing_atom(d.value_type),
           lifecycle: String.to_existing_atom(d.lifecycle),
           expires_on: expires_on,
           variants: variants
       }}
    end
  end

  # 05 §9: the schema is the `Ket.Flags.Schema` subset; every variant value must satisfy it
  defp schema(nil), do: :ok

  defp schema(s) do
    case Schema.check(s) do
      :ok -> :ok
      {:error, {ptr, msg}} -> err("value_schema" <> ptr, msg)
    end
  end

  defp schema_values(nil, _variants), do: :ok

  defp schema_values(s, variants) do
    variants
    |> Enum.with_index()
    |> Enum.find_value(:ok, fn {v, i} ->
      case Schema.validate(s, v["value"]) do
        :ok -> nil
        {:error, {ptr, msg}} -> err("variants[#{i}].value" <> ptr, "#{msg} (value_schema)")
      end
    end)
  end

  defp default_variants("boolean"), do: @bool_variants
  # a branch flag without variants routes nobody (its only variant is the control, 03 §21.7)
  defp default_variants("branch"), do: [%{"key" => "off", "value" => nil}]
  defp default_variants(_), do: nil

  defp enum_values("enum", vs) do
    with :ok <-
           check(
             is_list(vs) and length(vs) in 1..50,
             "enum_values",
             "enum flags need 1 to 50 members"
           ),
         :ok <-
           all(
             vs,
             "enum_values",
             &(is_binary(&1) and &1 =~ @name),
             "must match [A-Za-z0-9_.-]{1,64}"
           ) do
      check(Enum.uniq(vs) == vs, "enum_values", "members must be unique")
    end
  end

  defp enum_values(_type, vs), do: check(vs == nil, "enum_values", "enum flags only")

  # R-15: scope, priority and visibility of branch flags; the project-wide unique priority is `Ket.Flags.Store`'s
  defp branch_definition(%{value_type: "branch"} = d) do
    with :ok <-
           check(
             d.client_visible == false,
             "client_visible",
             "branch flags are never client-visible"
           ),
         :ok <-
           check(
             is_integer(d.branch_priority) and d.branch_priority in 0..1_000_000,
             "branch_priority",
             "branch flags need an integer priority 0..1000000"
           ),
         :ok <-
           check(
             is_list(d.branch_scope) and length(d.branch_scope) in 1..@max_scope,
             "branch_scope",
             "branch flags need 1 to #{@max_scope} selectors"
           ),
         :ok <-
           all(
             d.branch_scope,
             "branch_scope",
             &(is_binary(&1) and &1 =~ @selector),
             "must be <script-glob> or <script-glob>#<hook-glob> (glob * only)"
           ),
         do:
           check(
             Enum.uniq(d.branch_scope) == d.branch_scope,
             "branch_scope",
             "lists a selector twice"
           )
  end

  defp branch_definition(d) do
    with :ok <- check(d.branch_scope == nil, "branch_scope", "branch flags only"),
         do: check(d.branch_priority == nil, "branch_priority", "branch flags only")
  end

  defp tags(tags) do
    with :ok <- check(is_list(tags) and length(tags) <= 20, "tags", "at most 20 tags"),
         do:
           all(
             tags,
             "tags",
             &(is_binary(&1) and String.length(&1) in 1..64),
             "must be 1 to 64 characters"
           )
  end

  defp date(nil), do: {:ok, nil}
  defp date(%Date{} = d), do: {:ok, d}

  defp date(s) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> err("expires_on", "must be a date (YYYY-MM-DD)")
    end
  end

  defp date(_), do: err("expires_on", "must be a date (YYYY-MM-DD)")

  defp variants(vs, d) do
    with :ok <- check(is_list(vs) and length(vs) in 1..20, "variants", "needs 1 to 20 variants") do
      vs
      |> Enum.with_index()
      |> reduce_ok([], &variant_step(&1, &2, d))
      |> reversed()
    end
  end

  defp variant_step({v, i}, acc, d) do
    with {:ok, v} <- variant(v, "variants[#{i}]", d),
         :ok <-
           check(
             not Enum.any?(acc, &(&1["key"] == v["key"])),
             "variants[#{i}].key",
             "is a duplicate"
           ),
         do: {:ok, [v | acc]}
  end

  defp variant(v, path, d) when is_map(v) do
    with :ok <-
           check(
             Map.keys(v) -- @variant_keys == [],
             path,
             "allowed fields: #{Enum.join(@variant_keys, ", ")}"
           ),
         :ok <-
           check(
             is_binary(v["key"]) and v["key"] =~ @name,
             path <> ".key",
             "must match [A-Za-z0-9_.-]{1,64}"
           ),
         :ok <- check(Map.has_key?(v, "value"), path <> ".value", "is required"),
         :ok <- optional_text(v["name"], path <> ".name", 200),
         :ok <- optional_text(v["description"], path <> ".description", 1000),
         {:ok, value} <- value(d.value_type, v["value"], d.enum_values, path <> ".value") do
      {:ok, Map.put(v, "value", value)}
    end
  end

  defp variant(_v, path, _d), do: err(path, "must be an object")

  @doc """
  Checks one value against a flag type (R-14) and the 32 KB value cap (§9); whole floats become integers for
  `integer`. For overrides, hooks and script `setState` as well as variants.
  """
  @spec value(String.t() | atom(), term(), [String.t()] | nil, String.t()) ::
          {:ok, term()} | {:error, Error.t()}
  def value(type, v, enum_values, path) when is_atom(type),
    do: value(Atom.to_string(type), v, enum_values, path)

  def value("integer", v, _, path) when is_float(v) and v == trunc(v) and abs(v) <= @max_safe,
    do: value("integer", trunc(v), nil, path)

  def value(type, v, enum_values, path) do
    cond do
      not typed?(type, v, enum_values) -> err(path, type_message(type))
      byte_size(Jason.encode!(v)) > @max_value_bytes -> err(path, "is larger than 32 KB")
      true -> {:ok, v}
    end
  end

  defp typed?("boolean", v, _), do: is_boolean(v)
  defp typed?("string", v, _), do: is_binary(v)
  defp typed?("number", v, _), do: is_number(v)
  defp typed?("integer", v, _), do: is_integer(v) and abs(v) <= @max_safe
  defp typed?("enum", v, members), do: is_binary(v) and v in (members || [])
  defp typed?("json", _v, _), do: true
  defp typed?("branch", v, _), do: branch_value?(v)
  defp typed?(_type, _v, _), do: false

  # R-15 variant values: null (no routing), a branch name, or {base: branch | null, scripts: {slug: branch}}
  defp branch_value?(nil), do: true
  defp branch_value?(b) when is_binary(b), do: branch_name?(b)

  defp branch_value?(%{} = m) do
    scripts = Map.get(m, "scripts", %{})

    Map.keys(m) -- ~w(base scripts) == [] and (m["base"] == nil or branch_name?(m["base"])) and
      is_map(scripts) and map_size(scripts) <= @max_scope and
      Enum.all?(scripts, fn {s, b} -> is_binary(s) and s =~ @slug and branch_name?(b) end)
  end

  defp branch_value?(_), do: false

  # a free branch (env branches deploy themselves, R-18)
  defp branch_name?(b),
    do:
      is_binary(b) and b =~ @branch and not String.starts_with?(b, "env/") and
        not String.contains?(b, "..")

  defp type_message("integer"), do: "must be an integer within ±(2^53 - 1)"

  defp type_message("branch"),
    do: "must be null, a branch name or {base, scripts: {slug: branch}}"

  defp type_message("enum"), do: "must be one of the flag's enum_values"
  defp type_message(type), do: "must be a #{type}"

  # --- environment state --------------------------------------------------------------------------------------

  @doc """
  Validates `changes` over `base` (the current state, atom keys) for the definition `flag` (`key`, `variants`).
  `graph` is `%{flag_key => %{variants: [key], prerequisites: [...]}}` of the env's other live flags (read only
  when prerequisites are set). Returns the full state with compiled rules and the derived `locality`. Rules are
  compiled only when `changes` has `:rules`; stored rules keep their KIR.
  """
  @spec state(map(), map(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def state(changes, base, flag, graph) do
    s = Map.merge(base, json(Map.take(changes, @state_fields)))
    keys = Enum.map(flag.variants, & &1["key"])

    with :ok <- bools(s),
         :ok <- check(s.off_variant in keys, "off_variant", "must be a variant key"),
         :ok <- serve(s.default_serve, "default_serve", "variant", keys),
         {:ok, rules} <- rules(s.rules, Map.has_key?(changes, :rules), keys),
         :ok <- no_branch_policy(flag, rules),
         :ok <- no_branch_hook(flag, s),
         :ok <- targets(s.targets, keys),
         :ok <- prerequisites(s.prerequisites, flag.key, graph),
         {:ok, unit_locality} <- bucket_by(s.bucket_by) do
      server? =
        unit_locality == :server or s.hook_enabled or s.allow_user_overrides or
          Enum.any?(rules, &(&1["locality"] == "server" or is_map_key(&1, "policy")))

      {:ok, Map.merge(s, %{rules: rules, locality: if(server?, do: :server, else: :local)})}
    end
  end

  defp bools(s) do
    case Enum.find(@state_bools, &(not is_boolean(Map.fetch!(s, &1)))) do
      nil -> :ok
      f -> err("#{f}", "must be a boolean")
    end
  end

  defp serve(m, path, variant_field, keys) when is_map(m) do
    allowed = [variant_field, "rollout", "split"]

    cond do
      Map.keys(m) -- allowed != [] ->
        err(path, "allowed fields: #{Enum.join(allowed, ", ")}")

      Map.has_key?(m, variant_field) ->
        with :ok <-
               check(
                 not Map.has_key?(m, "split") and not Map.has_key?(m, "rollout"),
                 path,
                 "#{variant_field} and rollout/split are exclusive"
               ),
             do:
               check(
                 m[variant_field] in keys,
                 "#{path}.#{variant_field}",
                 "must be a variant key"
               )

      Map.has_key?(m, "split") ->
        with :ok <-
               check(
                 rollout?(Map.get(m, "rollout", @full)),
                 "#{path}.rollout",
                 "must be an integer 0..100000"
               ),
             do: split(m["split"], "#{path}.split", keys)

      true ->
        err(path, "needs #{variant_field} or split")
    end
  end

  defp serve(_m, path, _f, _keys), do: err(path, "must be an object")

  defp rollout?(r), do: is_integer(r) and r in 0..@full

  @doc "Checks a split `[[variant, weight], ...]` over the variant `keys` (weights sum to 100000), as `path`."
  @spec split(term(), String.t(), [String.t()]) :: :ok | {:error, Error.t()}
  def split(split, path, keys) when is_list(split) and split != [] do
    pairs? = Enum.all?(split, &match?([k, w] when is_binary(k) and is_integer(w) and w >= 0, &1))

    cond do
      not pairs? ->
        err(path, "must be [[variant, weight], ...] with integer weights")

      Enum.any?(split, fn [k, _] -> k not in keys end) ->
        err(path, "names an unknown variant")

      Enum.uniq_by(split, &hd/1) != split ->
        err(path, "lists a variant twice")

      Enum.sum(Enum.map(split, &List.last/1)) != @full ->
        err(path, "weights must sum to 100000")

      true ->
        :ok
    end
  end

  def split(_split, path, _keys), do: err(path, "must be a non-empty list")

  defp rules(rules, compile?, keys) do
    with :ok <-
           check(
             is_list(rules) and length(rules) <= @max_rules,
             "rules",
             "must be a list of at most #{@max_rules} rules"
           ) do
      explicit = for %{"id" => id} <- rules, do: id

      rules
      |> Enum.with_index()
      |> reduce_ok({[], explicit}, &rule_step(&1, &2, compile?, keys))
      |> case do
        {:ok, {acc, _}} -> {:ok, Enum.reverse(acc)}
        error -> error
      end
    end
  end

  defp rule_step({r, i}, {acc, taken}, compile?, keys) do
    path = "rules[#{i}]"

    with {:ok, r} <- if(compile?, do: compile_rule(r, path, taken), else: {:ok, r}),
         :ok <- check(r["id"] not in Enum.map(acc, & &1["id"]), path <> ".id", "is a duplicate"),
         :ok <- rule_serve(r, path, keys),
         do: {:ok, {[r | acc], [r["id"] | taken]}}
  end

  # a `policy` rule (05 §8.6.4) serves through the policy: `{"id": pol_ id or key, "fallback": variant}`;
  # `Ket.Flags.Store` checks the policy itself (it lists this flag, the env matches)
  defp rule_serve(%{"policy" => pol} = r, path, keys) do
    cond do
      Enum.any?(~w(serve rollout split salt), &Map.has_key?(r, &1)) ->
        err(path, "policy and serve, rollout, split or salt are exclusive")

      not is_map(pol) or Map.keys(pol) -- ~w(id fallback) != [] ->
        err(path <> ".policy", "must be {id, fallback}")

      not (is_binary(pol["id"]) and pol["id"] =~ ~r/\A[a-z0-9_\-]{1,80}\z/) ->
        err(path <> ".policy.id", "must be a pol_ id or a policy key")

      pol["fallback"] not in keys ->
        err(path <> ".policy.fallback", "must be a variant key")

      true ->
        :ok
    end
  end

  defp rule_serve(r, path, keys),
    do: serve(Map.take(r, ~w(serve rollout split)), path, "serve", keys)

  # R-15: branch flags cannot use a policy rule
  defp no_branch_policy(flag, rules) do
    if to_string(Map.get(flag, :value_type)) == "branch" and
         Enum.any?(rules, &is_map_key(&1, "policy")),
       do: err("rules", "branch flags cannot use a policy rule"),
       else: :ok
  end

  # R-15: a `flags.evaluate` script choosing which scripts run is circular
  defp no_branch_hook(flag, s) do
    branch? = to_string(Map.get(flag, :value_type)) == "branch"

    cond do
      branch? and s.hook_enabled ->
        err("hook_enabled", "branch flags cannot use a flags.evaluate hook")

      # dispatch knows only the verified app user id, so any other unit is always missing and routes nobody
      branch? and s.bucket_by != "user" ->
        err("bucket_by", "branch flags bucket by user (dispatch knows only the app user id)")

      true ->
        :ok
    end
  end

  defp compile_rule(r, path, taken) when is_map(r) do
    r = Map.drop(r, @derived_keys)
    id = r["id"] || next_id(taken)
    expr = Map.get(r, "expr", "true")

    with :ok <-
           check(
             Map.keys(r) -- @rule_keys == [],
             path,
             "allowed fields: #{Enum.join(@rule_keys, ", ")}"
           ),
         :ok <-
           check(
             is_binary(id) and id =~ @name,
             path <> ".id",
             "must match [A-Za-z0-9_.-]{1,64}"
           ),
         :ok <- check(is_binary(expr), path <> ".expr", "must be a KEX string"),
         :ok <-
           check(
             r["salt"] == nil or (is_binary(r["salt"]) and r["salt"] =~ @name),
             path <> ".salt",
             "must match [A-Za-z0-9_.-]{1,64}"
           ),
         :ok <- optional_text(r["name"], path <> ".name", 200),
         :ok <- optional_text(r["description"], path <> ".description", 1000) do
      case Expr.compile(expr) do
        {:ok, c} ->
          {:ok,
           Map.merge(r, %{
             "id" => id,
             "expr" => expr,
             "kir" => c.kir,
             "locality" => Atom.to_string(c.locality),
             "regex" => c.regex,
             "cohorts" => c.cohorts
           })}

        {:error, e} ->
          err(path <> ".expr", e.message, %{line: e.line, col: e.col, hint: e.hint})
      end
    end
  end

  defp compile_rule(_r, path, _taken), do: err(path, "must be an object")

  defp next_id(taken),
    do: 1 |> Stream.iterate(&(&1 + 1)) |> Stream.map(&"r#{&1}") |> Enum.find(&(&1 not in taken))

  defp targets(t, keys) when is_map(t) do
    {sets, lists} = t |> Map.values() |> Enum.split_with(&is_map/1)
    ids = List.flatten(lists)

    cond do
      Enum.any?(Map.keys(t), &(&1 not in keys)) ->
        err("targets", "keys must be variant keys")

      not Enum.all?(sets, &set_ref?/1) ->
        err("targets", ~s(a large list is {"set": id} as flags.upload_targets stores it))

      not Enum.all?(lists, &is_list/1) or
          not Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..256)) ->
        err("targets", "each variant maps to a list of ids (1 to 256 bytes)")

      # larger lists are target sets (05 §2.1): flags.upload_targets
      length(ids) > @max_targets ->
        err("targets", "at most #{@max_targets} ids in total inline; upload larger lists")

      true ->
        :ok
    end
  end

  defp targets(_t, _keys), do: err("targets", "must be an object {variant: [ids]}")

  # a target set reference; `Ket.Flags.Store` checks that it names a committed upload of this flag and env
  defp set_ref?(%{"set" => id} = m) when is_binary(id), do: Map.keys(m) -- ["set", "count"] == []
  defp set_ref?(_), do: false

  defp prerequisites([], _key, _graph), do: :ok

  defp prerequisites(ps, key, graph) when is_list(ps) and length(ps) <= @max_prereqs do
    ps
    |> Enum.with_index()
    |> reduce_ok(nil, fn {p, i}, _ -> prerequisite(p, "prerequisites[#{i}]", key, graph) end)
    |> case do
      {:ok, _} -> acyclic(Map.put(graph, key, %{variants: [], prerequisites: ps}))
      error -> error
    end
  end

  defp prerequisites(_ps, _key, _graph),
    do: err("prerequisites", "must be a list of at most #{@max_prereqs}")

  defp prerequisite(%{"flag" => f, "variants" => [_ | _] = vs} = p, path, key, graph)
       when map_size(p) == 2 do
    cond do
      f == key -> err(path <> ".flag", "a flag cannot be its own prerequisite")
      not Map.has_key?(graph, f) -> err(path <> ".flag", "no live flag #{inspect(f)}")
      vs -- graph[f].variants != [] -> err(path <> ".variants", "must be variant keys of #{f}")
      true -> {:ok, nil}
    end
  end

  defp prerequisite(_p, path, _key, _graph),
    do: err(path, "must be {flag, variants: [variant, ...]}")

  # 05 §4.4: no cycles, depth ≤ 5 for every flag (this one may extend another flag's chain)
  defp acyclic(graph) do
    depths = Enum.map(Map.keys(graph), &depth(graph, &1, []))

    cond do
      :cycle in depths ->
        err("prerequisites", "would create a prerequisite cycle")

      Enum.max(depths) > @max_depth ->
        err("prerequisites", "chains are at most #{@max_depth} deep")

      true ->
        :ok
    end
  end

  defp depth(graph, key, seen) do
    if key in seen do
      :cycle
    else
      graph
      |> Map.get(key, %{prerequisites: []})
      |> Map.fetch!(:prerequisites)
      |> Enum.reduce_while(0, &deeper(graph, &1["flag"], [key | seen], &2))
    end
  end

  defp deeper(graph, f, seen, acc) do
    case depth(graph, f, seen) do
      :cycle -> {:halt, :cycle}
      d -> {:cont, max(acc, d + 1)}
    end
  end

  defp bucket_by(b) when b in ["user", "anonymous"], do: {:ok, :local}
  defp bucket_by("usr"), do: {:ok, :server}

  defp bucket_by("attr:" <> path) do
    with :ok <- check(path =~ @attr, "bucket_by", "attr:<path> needs a dotted context path") do
      case Expr.compile("has(" <> path <> ")") do
        {:ok, c} -> {:ok, c.locality}
        {:error, e} -> err("bucket_by", e.message)
      end
    end
  end

  defp bucket_by(_), do: err("bucket_by", "must be user, anonymous, usr or attr:<path>")

  # --- helpers ------------------------------------------------------------------------------------------------

  # nested values as the JSON columns store them: string keys
  defp json(attrs), do: Map.new(attrs, fn {k, v} -> {k, roundtrip(v)} end)

  defp roundtrip(v) when (is_map(v) and not is_struct(v)) or is_list(v),
    do: v |> Jason.encode!() |> Jason.decode!()

  defp roundtrip(v), do: v

  defp str(a) when is_atom(a) and not is_nil(a), do: Atom.to_string(a)
  defp str(s), do: s

  defp text(v, path, min, max),
    do:
      check(
        is_binary(v) and String.length(v) in min..max,
        path,
        "must be #{min} to #{max} characters"
      )

  defp optional_text(nil, _path, _max), do: :ok
  defp optional_text(v, path, max), do: text(v, path, 0, max)

  defp all(list, path, fun, msg) do
    case Enum.find_index(list, &(not fun.(&1))) do
      nil -> :ok
      i -> err("#{path}[#{i}]", msg)
    end
  end

  defp reduce_ok(enum, acc, fun) do
    Enum.reduce_while(enum, {:ok, acc}, fn x, {:ok, acc} ->
      case fun.(x, acc) do
        {:ok, acc} -> {:cont, {:ok, acc}}
        error -> {:halt, error}
      end
    end)
  end

  defp reversed({:ok, acc}), do: {:ok, Enum.reverse(acc)}
  defp reversed(error), do: error

  defp check(true, _path, _msg), do: :ok
  defp check(_, path, msg), do: err(path, msg)

  @doc false
  def err(path, msg, extra \\ %{}),
    do:
      {:error,
       Error.new(:invalid_input, "#{path}: #{msg}", %{
         errors: [Map.merge(%{path: path, message: msg}, extra)]
       })}
end

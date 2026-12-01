defmodule Ket.AI.RoutingRules do
  @moduledoc """
  Env routing rules (04 §7.2, stage 2 of the §7.1 pipeline): an ordered list per environment, at most 200 rules.
  `when` is KEX (the flags compiler `Ket.Flags.Expr`, with the routing variables of `vars/0` and `flag("<key>")`);
  `then` (stored as `action`) is one of

    * `{"route": "<alias>"}`: the request continues with that alias (or `ket.auto`, or a `<provider>/<model>`
      direct name); may carry `params` too;
    * `{"params": {...}}`: request fields set over the client's, by name in the ingress format (not `model` or
      `stream`);
    * `{"deny": "<code>", "message"?: "..."}`: the request fails with that error code
      (`model_not_allowed`, `forbidden`, `rate_limited`, `budget_exceeded`, `guardrail_blocked`, `invalid_input`).

  The first enabled rule whose `when` is true wins; a rule whose `when` errors at run time (OD-47) does not match.
  `compiled/1` is what the env AI snapshot holds (`Ket.AI.Snapshot`); changes flush it after commit.

  Variables (`vars/0`): `request.{model, format, kind, messages_length, est_input_tokens, has_tools, has_images,
  stream, properties.*, variant, preset}` (variant suffixes and request preset, §25.1), `user.{id, appId, props.*, cohorts}` and `inCohort("<key>")`, `client`, `key.{name, kind}`,
  `conversation.{length, tokens}`, `spending.{day|month}.{requests|tokens|cost_micros}` and `user.spending.*`.
  Unknown values are null (a comparison with null is false).
  """
  import Ecto.Query

  alias Ket.AI.{Aliases, RoutingRule, Snapshot}
  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Flags.{Expr, KIR}
  alias Ket.Flags.KIR.Eval

  @max_rules 200
  @max_params_bytes 16_384
  @deny_atoms ~w(model_not_allowed forbidden rate_limited budget_exceeded guardrail_blocked invalid_input)a
  @deny_codes Enum.map(@deny_atoms, &Atom.to_string/1)
  @fixed_params ~w(model stream)

  @vars %{
    "request.model" => :string,
    "request.format" => :string,
    "request.kind" => :string,
    "request.messages_length" => :number,
    "request.est_input_tokens" => :number,
    "request.has_tools" => :bool,
    "request.has_images" => :bool,
    "request.stream" => :bool,
    "request.properties.*" => :dyn,
    "request.variant" => :string,
    "request.preset" => :string,
    "user.cohorts" => :list,
    "key.name" => :string,
    "key.kind" => :string,
    "conversation.length" => :number,
    "conversation.tokens" => :number,
    "spending.*" => :number,
    "user.spending.*" => :number
  }

  @doc "The routing variables (KEX custom schema, 04 §7.2)."
  def vars, do: @vars

  @doc "The error codes a `deny` action may use."
  def deny_codes, do: @deny_codes

  @doc "The `Ket.Error` code of a stored `deny` value."
  def deny_atom(code), do: Enum.find(@deny_atoms, :forbidden, &(Atom.to_string(&1) == code))

  @doc "Compiles a `when` expression against the routing variables: `{:ok, compiled}` or `invalid_input`."
  @spec compile(String.t()) :: {:ok, map()} | {:error, Error.t()}
  def compile(src) when is_binary(src) do
    case Expr.compile(src, vars: @vars, builtins: true, flag_fn: true) do
      {:ok, c} ->
        {:ok, c}

      {:error, %{line: l, col: c, message: m, hint: h}} ->
        {:error,
         Error.new(:invalid_input, "when: #{l}:#{c}: #{m}", %{
           field: "when",
           line: l,
           col: c,
           hint: h
         })}
    end
  end

  def compile(_),
    do: {:error, Error.new(:invalid_input, "when is a KEX string", %{field: "when"})}

  # --- reads ------------------------------------------------------------------------------------------------------

  @doc "A page of `env_id`'s rules in evaluation order."
  @spec list(String.t(), keyword()) ::
          {:ok, {[RoutingRule.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts) do
    from(r in RoutingRule, where: r.env_id == ^env_id)
    |> Repo.Page.query([asc: :position, asc: :id], opts[:limit], opts[:after])
  end

  @doc "One rule of `env_id`."
  @spec get(String.t(), String.t()) :: {:ok, RoutingRule.t()} | {:error, Error.t()}
  def get(env_id, id) do
    case Ket.ID.decode(id, "rtr") do
      {:ok, _} ->
        case Repo.get_by(RoutingRule, id: id, env_id: env_id) do
          nil -> {:error, Error.new(:not_found, "no routing rule #{id} in this environment")}
          r -> {:ok, r}
        end

      :error ->
        {:error, Error.new(:invalid_input, "rule is a rtr_ id")}
    end
  end

  # --- writes -----------------------------------------------------------------------------------------------------

  @doc """
  Creates a rule from `name`, `when`, `then` (or `action`), `enabled` (default true) and `position` (0-based;
  default last; the rules at and after it move down one).
  """
  @spec create(String.t(), map()) :: {:ok, RoutingRule.t()} | {:error, Error.t()}
  def create(env_id, attrs) do
    attrs = stringify(attrs)

    with {:ok, env} <- env(env_id),
         {:ok, fields} <- fields(env, attrs, true) do
      Repo.transact_write(fn -> insert_rule(env_id, attrs["position"], fields) end)
    end
  end

  defp insert_rule(env_id, position, fields) do
    rules = ordered(env_id)

    if length(rules) >= @max_rules do
      {:error, Error.new(:invalid_input, "an environment has at most #{@max_rules} rules")}
    else
      pos = clamp(position, length(rules))
      shift(rules, pos, 1)
      rule = Repo.insert!(struct(%RoutingRule{env_id: env_id, position: pos}, fields))
      changed(env_id)
      {:ok, rule}
    end
  end

  @doc "Changes a rule's `name`, `when`, `then`, `enabled`; `{:ok, rule, changes}`."
  @spec update(String.t(), String.t(), map()) ::
          {:ok, RoutingRule.t(), map()} | {:error, Error.t()}
  def update(env_id, id, attrs) do
    attrs = stringify(attrs)

    with {:ok, env} <- env(env_id),
         {:ok, rule} <- get(env_id, id),
         {:ok, fields} <- fields(env, attrs, false),
         {:ok, updated} <- rule |> Ecto.Changeset.change(fields) |> Repo.update() do
      Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)

      changes =
        for f <- [:name, :when_expr, :action, :enabled],
            Map.get(rule, f) != Map.get(updated, f),
            into: %{},
            do: {f, [Map.get(rule, f), Map.get(updated, f)]}

      {:ok, updated, changes}
    end
  end

  @doc "Deletes a rule; the later ones move up."
  @spec delete(String.t(), String.t()) :: {:ok, RoutingRule.t()} | {:error, Error.t()}
  def delete(env_id, id) do
    Repo.transact_write(fn ->
      with {:ok, rule} <- get(env_id, id) do
        Repo.delete!(rule)
        renumber(ordered(env_id))
        changed(env_id)
        {:ok, rule}
      end
    end)
  end

  @doc "Sets the evaluation order: `ids` lists every rule of the environment once."
  @spec reorder(String.t(), [String.t()]) :: {:ok, [RoutingRule.t()]} | {:error, Error.t()}
  def reorder(env_id, ids) when is_list(ids) do
    Repo.transact_write(fn ->
      rules = ordered(env_id)
      by_id = Map.new(rules, &{&1.id, &1})

      if Enum.sort(ids) == Enum.sort(Map.keys(by_id)) and length(ids) == length(rules) do
        rules = renumber(Enum.map(ids, &Map.fetch!(by_id, &1)))
        changed(env_id)
        {:ok, rules}
      else
        {:error,
         Error.new(:invalid_input, "ids must list every rule of the environment exactly once")}
      end
    end)
  end

  defp ordered(env_id),
    do:
      Repo.all(
        from(r in RoutingRule, where: r.env_id == ^env_id, order_by: [asc: r.position, asc: r.id])
      )

  # positions are 0..n-1; moving through a temporary offset never needs a unique index
  defp shift(rules, from, by) do
    for r <- rules, r.position >= from do
      Repo.update_all(from(x in RoutingRule, where: x.id == ^r.id),
        set: [position: r.position + by]
      )
    end
  end

  defp renumber(rules) do
    rules
    |> Enum.with_index()
    |> Enum.map(fn {r, i} ->
      if r.position != i,
        do: Repo.update_all(from(x in RoutingRule, where: x.id == ^r.id), set: [position: i])

      %{r | position: i}
    end)
  end

  defp clamp(p, n) when is_integer(p), do: p |> max(0) |> min(n)
  defp clamp(_, n), do: n

  defp fields(env, attrs, creating?) do
    with {:ok, f1} <- name(attrs["name"], creating?),
         {:ok, f2} <- when_expr(attrs["when"], creating?),
         {:ok, f3} <- action(env, attrs["then"] || attrs["action"], creating?),
         {:ok, f4} <- enabled(attrs["enabled"]) do
      {:ok, Enum.reduce([f2, f3, f4], f1, &Map.merge(&2, &1))}
    end
  end

  defp name(nil, false), do: {:ok, %{}}

  defp name(n, _) when is_binary(n) and byte_size(n) in 1..200, do: {:ok, %{name: n}}

  defp name(_, _),
    do: {:error, Error.new(:invalid_input, "name is 1 to 200 bytes", %{field: "name"})}

  defp when_expr(nil, false), do: {:ok, %{}}

  defp when_expr(src, _) do
    with {:ok, _} <- compile(src), do: {:ok, %{when_expr: src}}
  end

  defp enabled(nil), do: {:ok, %{}}
  defp enabled(b) when is_boolean(b), do: {:ok, %{enabled: b}}

  defp enabled(_),
    do: {:error, Error.new(:invalid_input, "enabled is a boolean", %{field: "enabled"})}

  defp action(_env, nil, false), do: {:ok, %{}}

  defp action(env, a, _) when is_map(a) do
    a = stringify(a)
    a = if is_map(a["params"]), do: Map.put(a, "params", stringify(a["params"])), else: a

    with :ok <- known_keys(a),
         :ok <- route(env, a["route"]),
         :ok <- params(a["params"]),
         :ok <- deny(a) do
      if Map.take(a, ["route", "params", "deny"]) == %{},
        do: action_error("then needs route, params or deny"),
        else: {:ok, %{action: Map.take(a, ["route", "params", "deny", "message"])}}
    end
  end

  defp action(_env, _a, _), do: action_error("then is an object: {route}, {params} or {deny}")

  defp known_keys(a) do
    case Map.keys(a) -- ["route", "params", "deny", "message"] do
      [] -> :ok
      [k | _] -> action_error("then has an unknown field #{k}")
    end
  end

  defp route(_env, nil), do: :ok
  defp route(_env, "ket.auto"), do: :ok

  defp route(env, r) when is_binary(r) and byte_size(r) in 1..512 do
    cond do
      String.contains?(r, "/") ->
        :ok

      match?({:ok, _}, Aliases.get(env.project_id, r)) ->
        :ok

      true ->
        action_error("route: no alias #{r} in this project")
    end
  end

  defp route(_env, _), do: action_error("route is an alias slug, ket.auto or <provider>/<model>")

  defp params(nil), do: :ok

  defp params(p) when is_map(p) do
    cond do
      Enum.any?(@fixed_params, &Map.has_key?(p, &1)) ->
        action_error("params may not set model or stream")

      byte_size(Jason.encode!(p)) > @max_params_bytes ->
        action_error("params are at most #{@max_params_bytes} bytes of JSON")

      true ->
        :ok
    end
  end

  defp params(_), do: action_error("params is an object")

  defp deny(%{"deny" => code} = a) when code in @deny_codes do
    cond do
      Map.has_key?(a, "route") or Map.has_key?(a, "params") ->
        action_error("deny cannot be combined with route or params")

      is_nil(a["message"]) or (is_binary(a["message"]) and byte_size(a["message"]) <= 500) ->
        :ok

      true ->
        action_error("message is at most 500 bytes")
    end
  end

  defp deny(%{"deny" => _}),
    do: action_error("deny is one of #{Enum.join(@deny_codes, ", ")}")

  defp deny(%{"message" => _}), do: action_error("message goes with deny")
  defp deny(_), do: :ok

  defp action_error(msg), do: {:error, Error.new(:invalid_input, msg, %{field: "then"})}

  # --- the hot path -------------------------------------------------------------------------------------------------

  @doc """
  The enabled rules of `env_id` in order, compiled for `match/3`: `%{id, name, kir, flags, action, model?}`. A rule
  whose stored expression no longer compiles (a compiler change) is left out. `model?` says whether `when` reads
  `request.model`: only those rules apply again when the router's stage 4b resolves an alias placeholder (04 §7.3b).
  """
  @spec compiled(String.t()) :: [map()]
  def compiled(env_id) do
    for r <- ordered(env_id),
        r.enabled,
        {:ok, c} <- [compile(r.when_expr)],
        {:ok, kir} <- [KIR.load(c.kir, %{"regex" => c.regex})] do
      %{
        id: r.id,
        name: r.name,
        kir: kir,
        flags: c.flags,
        action: r.action,
        model?: String.contains?(r.when_expr, "request.model")
      }
    end
  end

  @doc "The flag keys any of `rules` reads with `flag()`."
  @spec flag_keys([map()]) :: [String.t()]
  def flag_keys(rules), do: rules |> Enum.flat_map(& &1.flags) |> Enum.uniq()

  @doc "The first rule of `rules` whose condition holds for `ctx` (the KEX context map), or nil."
  @spec match([map()], map(), keyword()) :: map() | nil
  def match(rules, ctx, opts \\ []),
    do: Enum.find(rules, &(Eval.eval_condition(&1.kir, ctx, opts) == {:ok, true}))

  # --- helpers ----------------------------------------------------------------------------------------------------

  defp env(env_id) do
    case Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "no environment #{inspect(env_id)}")}
      e -> {:ok, e}
    end
  end

  defp changed(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
end

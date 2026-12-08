defmodule Ket.Messaging.Journeys.CustomNodes do
  @moduledoc """
  Custom journey nodes (n8n-style, 05 §11.1.1, R-28): a script registers `journeys.node(slug, def).run` (hook
  `journeys.node:<slug>`, JS or Elixir); journeys use the slug in `custom` nodes, each with its own settings.

    * `list/1`: the definitions deployed in an env, read off the scripts registry (`Ket.Scripts.Dispatch.keyed/2`;
      the handler carries the normalized `Ket.Scripts.JourneyNode` definition), with the providing script and the
      `schema_hash`. Two scripts registering one slug are refused at deploy (`check_deploy/3`, `conflict`).
    * `check/4` (publish, `journeys.validate`): the definition is deployed, `settings` validate against `input`
      (literals against their field schema, bindings parse as Liquid over the template variable namespace,
      required fields are set or defaulted), every declared port is wired or `null` and no other port is. `refs/1`
      finds the `nodes.<id>.output.<field>` reads of a source string (bindings, branch KEX, templates).
    * `run/2` (the step): the pinned schema still fits (`schema_mismatch` when a wired port, a read output field or
      a new required input is gone), bindings are rendered and coerced to the field types, the input validated,
      then a `sync` node invokes the handler in the step job (deadline = its timeout, no retries) and a `durable`
      one returns `{:durable, input}`: the engine parks the enrollment (`waiting_for = "node:<id>"`) and queues
      `Ket.Messaging.Jobs.Node`. `invoke/4` calls the handler with the idempotency key
      `sha256(enrollment, node, step_seq)`; `result/5` checks `{port, data}` (port in `outputs`, `data` ≤ 4 KB
      and valid against `output`), stores `data` at `vars.nodes.<id>.output` and applies `ctx.setVar`. Errors
      take the node's `error` port (with `vars.nodes.<id>.error = {code, message}`) when it declares one, else
      the journey's `on_error`.
  """
  alias Ket.Error
  alias Ket.Flags.Schema
  alias Ket.Messaging.Templates.{Context, Liquid}
  alias Ket.Scripts.{Deployments, Dispatch, HookUser, JourneyNode}

  @family "journeys.node"
  @max_data 4_096
  @max_vars 16_384
  @ref ~r/nodes\.([A-Za-z0-9_-]{1,64})\.output\.([A-Za-z0-9_$]+)/

  # --- definitions ---------------------------------------------------------------------------------------------------

  @doc """
  The custom nodes deployed in `env_id`: `[%{slug, def, script, script_id, schema_hash, conflict}]` sorted by
  slug (`conflict`: more than one script registers the slug; the deploy check refuses that, an older registry may
  still show it).
  """
  @spec list(String.t()) :: [map()]
  def list(env_id) do
    for {slug, hs} <- Dispatch.keyed(env_id, @family),
        h <- [Enum.find(hs, &is_map(&1[:node]))],
        h != nil do
      %{
        slug: slug,
        def: h.node,
        script: h.script,
        script_id: h[:script_id],
        schema_hash: JourneyNode.schema_hash(h.node),
        conflict: hs |> Enum.map(& &1[:script_id]) |> Enum.uniq() |> length() > 1
      }
    end
  end

  @doc "The deployed custom node `slug` of `env_id`, or nil."
  @spec get(String.t(), String.t()) :: map() | nil
  def get(env_id, slug), do: Enum.find(list(env_id), &(&1.slug == slug))

  @doc "A palette entry (`journeys.node_types`) of a deployed custom node."
  @spec palette(map(), [map()]) :: map()
  def palette(n, used_by \\ []) do
    d = n.def

    %{
      type: "custom",
      node: n.slug,
      name: d["name"],
      icon: d["icon"],
      description: d["description"],
      fields: Map.keys(get_in(d, ["input", "properties"]) || %{}),
      outputs: d["outputs"],
      custom: true,
      input: d["input"],
      output: d["output"],
      execution: d["execution"],
      timeout_ms: d["timeoutMs"],
      max_attempts: d["maxAttempts"],
      script: n.script,
      schema_hash: n.schema_hash,
      conflict: n.conflict,
      used_by: used_by
    }
  end

  @doc """
  Deploy check (`config :ket, Ket.Scripts.Deployments, deploy_checks:`): a `journeys.node:<slug>` that another
  script already registers in the env is a `conflict`.
  """
  @spec check_deploy(map(), String.t(), [String.t()]) :: :ok | {:error, Error.t()}
  def check_deploy(%{project_id: pid, env_id: env_id}, script_id, hook_ids)
      when is_binary(env_id) do
    mine = for "journeys.node:" <> slug <- hook_ids, do: "journeys.node:" <> slug

    taken =
      if mine == [],
        do: [],
        else:
          for(
            h <- Deployments.project_hooks(pid),
            h.env_id == env_id and h.hook in mine and h.script_id != script_id,
            uniq: true,
            do: {h.hook, h.script}
          )

    case taken do
      [] ->
        :ok

      [{hook, script} | _] ->
        {:error,
         Error.new(
           :conflict,
           "#{hook} is already registered by script #{script} in this environment",
           %{
             hook: hook,
             script: script
           }
         )}
    end
  end

  def check_deploy(_target, _script_id, _hook_ids), do: :ok

  # --- publish checks ------------------------------------------------------------------------------------------------

  @doc """
  Checks custom node `n` (id `id`) against the env's definitions (`defs`, `list/1` by slug). `{errors, compiled}`:
  errors are `{field, message}`; `compiled` is nil when the node cannot run.
  """
  @spec check(map(), String.t(), map(), map()) :: {[{String.t(), String.t()}], map() | nil}
  def check(defs, _id, n, _nodes) do
    slug = n["node"]

    case defs[slug] do
      nil ->
        {[{"node", "custom node #{inspect(slug)} is not deployed in this environment"}], nil}

      %{conflict: true} ->
        {[{"node", "custom node #{slug} is registered by more than one script"}], nil}

      found ->
        checked(found, n)
    end
  end

  defp checked(found, n) do
    d = found.def
    settings = n["settings"] || %{}
    ports = n["ports"] || %{}

    errors =
      if is_map(settings) and is_map(ports),
        do: settings_errors(d["input"], settings) ++ port_errors(d["outputs"], ports),
        else: [{"settings", "settings and ports must be objects"}]

    compiled = %{
      "type" => "custom",
      "node" => found.slug,
      "script" => found.script,
      "settings" => settings,
      "ports" => ports,
      "schema_hash" => found.schema_hash,
      "outputs" => d["outputs"],
      "input_required" => List.wrap(d["input"]["required"]),
      "execution" => d["execution"],
      "timeout_ms" => d["timeoutMs"],
      "max_attempts" => d["maxAttempts"],
      "used_fields" => []
    }

    {errors, if(errors == [], do: compiled)}
  end

  defp settings_errors(input, settings) do
    props = input["properties"] || %{}

    unknown =
      for k <- Map.keys(settings) -- Map.keys(props),
          do: {"settings.#{k}", "is not a field of this node"}

    missing =
      for k <- List.wrap(input["required"]),
          not Map.has_key?(settings, k),
          not Map.has_key?(props[k] || %{}, "default"),
          do: {"settings.#{k}", "is required"}

    fields =
      for {k, v} <- settings,
          Map.has_key?(props, k),
          e <- field_errors(props[k], v),
          do: {"settings.#{k}", e}

    unknown ++ missing ++ fields
  end

  defp field_errors(schema, v) do
    if binding?(v), do: binding_errors(v), else: literal_errors(schema, v)
  end

  defp literal_errors(schema, v) do
    case Schema.validate(schema, v) do
      :ok -> []
      {:error, {path, msg}} -> [String.trim("#{path} #{msg}")]
    end
  end

  defp binding_errors(src) do
    case Liquid.parse(src, :text) do
      {:ok, _tpl, info} ->
        known = Context.roots() ++ info.locals

        for [root | _] <- info.vars,
            root not in known,
            do: "#{root} is not a template variable (#{Enum.join(Context.roots(), ", ")})"

      {:error, [first | _]} ->
        ["binding: " <> first]
    end
  end

  defp port_errors(outputs, ports) do
    open =
      for p <- outputs,
          not Map.has_key?(ports, p),
          do: {"ports.#{p}", "wire the #{p} port or set it to null"}

    extra = for p <- Map.keys(ports) -- outputs, do: {"ports.#{p}", "the node has no #{p} port"}
    open ++ extra
  end

  @doc "Whether a settings value is a binding (Liquid over the template variable namespace)."
  @spec binding?(term()) :: boolean()
  def binding?(v), do: is_binary(v) and (String.contains?(v, "{{") or String.contains?(v, "{%"))

  @doc "The `{node_id, field}` pairs a source string reads through `nodes.<id>.output.<field>`."
  @spec refs(term()) :: [{String.t(), String.t()}]
  def refs(src) when is_binary(src),
    do: for([_, id, f] <- Regex.scan(@ref, src), uniq: true, do: {id, f})

  def refs(%{} = m), do: m |> Map.values() |> Enum.flat_map(&refs/1) |> Enum.uniq()
  def refs(l) when is_list(l), do: l |> Enum.flat_map(&refs/1) |> Enum.uniq()
  def refs(_), do: []

  # --- run -----------------------------------------------------------------------------------------------------------

  @doc """
  The step of custom node `n` for step state `s` (`Ket.Messaging.Journeys.Nodes`): a `{:next, …}` / `{:error, …}`
  result for a sync node, `{:durable, input}` for a durable one.
  """
  @spec run(map(), map()) :: tuple()
  def run(n, s) do
    with {:ok, found} <- deployed(s.e.env_id, n),
         {:ok, input} <- input(n, found.def, s) do
      case n["execution"] do
        "sync" -> s.e |> invoke(s.j, n, s.node_id, input) |> result(n, s.node_id, s.e, input)
        _ -> {:durable, input}
      end
    else
      {:error, code, msg} -> error(n, s.node_id, s.e, code, msg, %{})
    end
  end

  defp deployed(env_id, n) do
    case get(env_id, n["node"]) do
      nil ->
        {:error, "not_deployed", "custom node #{n["node"]} is not deployed in this environment"}

      found ->
        {:ok, found}
    end
  end

  @doc """
  Whether the current definition `d` still fits compiled node `n`: the published version pins `schema_hash`; a
  changed definition runs on unless a wired port, an output field later nodes read or a new required input (not
  set, without a default) is gone or added (`schema_mismatch`).
  """
  @spec fits?(map(), map()) :: :ok | {:error, String.t(), String.t()}
  def fits?(n, d) do
    port = gone(keys(n["ports"]), List.wrap(d["outputs"]))
    field = gone_field(n, get_in(d, ["output", "properties"]))
    input = gone(List.wrap(get_in(d, ["input", "required"])), provided(n, d))

    cond do
      port -> {:error, "schema_mismatch", "port #{port} was removed from the node"}
      field -> {:error, "schema_mismatch", "output field #{field} was removed"}
      input -> {:error, "schema_mismatch", "the node now requires input #{input}"}
      true -> :ok
    end
  end

  # the first of `wanted` missing from `have`, or nil
  defp gone(wanted, have), do: List.first(wanted -- have)

  defp gone_field(n, props) when is_map(props),
    do: gone(List.wrap(n["used_fields"]), Map.keys(props))

  defp gone_field(_n, _props), do: nil

  # the inputs the published node gives: its settings, the fields with a default, the inputs required at publish
  defp provided(n, d) do
    defaults = for {k, %{"default" => _}} <- get_in(d, ["input", "properties"]) || %{}, do: k
    keys(n["settings"]) ++ defaults ++ List.wrap(n["input_required"])
  end

  defp keys(m) when is_map(m), do: Map.keys(m)
  defp keys(_), do: []

  @doc "Resolves `settings` (bindings rendered and coerced, defaults filled) and validates them against `input`."
  @spec input(map(), map(), map()) :: {:ok, map()} | {:error, String.t(), String.t()}
  def input(n, d, s) do
    with :ok <- fits?(n, d) do
      props = get_in(d, ["input", "properties"]) || %{}
      settings = n["settings"] || %{}

      data =
        if Enum.any?(Map.values(settings), &binding?/1), do: namespace(s, flag_keys(settings))

      resolved =
        for {k, p} <- props,
            v <- [setting(settings, k, p, data, s.now)],
            v != nil,
            into: %{},
            do: {k, v}

      case Schema.validate(d["input"], resolved) do
        :ok -> {:ok, resolved}
        {:error, {path, msg}} -> {:error, "invalid_input", String.trim("input#{path} #{msg}")}
      end
    end
  end

  defp setting(settings, k, p, data, now) do
    case settings do
      %{^k => v} -> resolve(v, p, data, now)
      _ -> p["default"]
    end
  end

  defp resolve(v, p, data, now) do
    if binding?(v), do: v |> render(data, now) |> coerce(p), else: v
  end

  defp render(src, data, now) do
    with {:ok, tpl, _} <- Liquid.parse(src, :text),
         {:ok, out, _unknown} <- Liquid.render(tpl, data, mode: :text, now: now, tz: data["tz"]) do
      out
    else
      _ -> nil
    end
  end

  @doc false
  # a rendered binding (a string) to the field's type; nil when it does not convert (validation then reports it)
  def coerce(nil, _p), do: nil
  def coerce(s, %{"type" => "string"}), do: s
  def coerce(s, %{"type" => "integer"}), do: parse_int(String.trim(s))
  def coerce(s, %{"type" => "number"}), do: parse_num(String.trim(s))
  def coerce(s, %{"type" => "boolean"}), do: bool(String.trim(s))
  def coerce(s, %{"type" => t}) when t in ~w(object array), do: decode(s)

  def coerce(s, %{"enum" => vs}),
    do: if(s in vs, do: s, else: decode(s))

  def coerce(s, _p), do: s

  defp parse_int(s) do
    case Integer.parse(s) do
      {i, ""} -> i
      _ -> nil
    end
  end

  defp parse_num(s) do
    case parse_int(s) do
      nil ->
        case Float.parse(s) do
          {f, ""} -> f
          _ -> nil
        end

      i ->
        i
    end
  end

  defp bool("true"), do: true
  defp bool("false"), do: false
  defp bool(_), do: nil

  defp decode(s) do
    case Jason.decode(s) do
      {:ok, v} -> v
      _ -> nil
    end
  end

  @doc false
  # the flag keys the bindings read (`flags.<key>`): only those are evaluated, as in a template
  def flag_keys(settings) do
    for v <- Map.values(settings),
        binding?(v),
        {:ok, _tpl, info} <- [Liquid.parse(v, :text)],
        ["flags", k | _] <- info.vars,
        uniq: true,
        do: k
  end

  # the template variable namespace (05 §11.5.2) of the enrollment, built by the script ctx builder
  defp namespace(s, flags) do
    e = s.e

    Context.build(%{
      env_id: e.env_id,
      user_id: e.user_id,
      event: e.event,
      vars: public_vars(e.vars),
      nodes: e.vars["nodes"] || %{},
      offer: e.vars["$offer"],
      journey: journey(s.j, e, s.node_id),
      flags: flags,
      now: s.now
    })
  end

  defp journey(j, e, node_id),
    do: %{"key" => j.key, "version" => e.version, "node" => node_id, "enrollmentId" => e.id}

  defp public_vars(vars),
    do: Map.reject(vars || %{}, fn {k, _} -> String.starts_with?(k, "$") or k == "nodes" end)

  @doc """
  Invokes the node's handler for enrollment `e` with the resolved `input`: `{:ok, result, effects}` or
  `{:error, code, message}`. The idempotency key is the same on every attempt.
  """
  @spec invoke(map(), map(), map(), String.t(), map()) ::
          {:ok, map(), [map()]} | {:error, String.t(), String.t()}
  def invoke(e, j, n, node_id, input) do
    key = idempotency_key(e, node_id)
    timeout = n["timeout_ms"] || 30_000

    ctx = fn ->
      %{
        user: HookUser.build(e.env_id, %{id: e.user_id}),
        journey: journey(j, e, node_id),
        input: input,
        vars: public_vars(e.vars),
        nodes: e.vars["nodes"] || %{},
        testMode: e.test == true
      }
    end

    opts = [trigger_id: key, idempotency_key: key, user: e.user_id, deadline_ms: timeout]

    e.env_id
    |> Dispatch.run(@family <> ":" <> n["node"], ctx, opts)
    |> await(timeout)
    |> outcome(n["node"])
  end

  defp await(%Task{} = t, timeout) do
    case Task.yield(t, timeout + 5_000) || Task.shutdown(t) do
      {:ok, r} -> r
      _ -> {:error, Error.new(:hook_failed, "timeout", %{status: :timeout})}
    end
  end

  defp await(r, _timeout), do: r

  defp outcome(:none, slug), do: {:error, "not_deployed", "no script handles custom node #{slug}"}
  defp outcome({:ok, %{results: [r | _]} = o}, _slug), do: {:ok, r, o.effects}
  defp outcome({:ok, _}, _slug), do: {:error, "no_result", "the node returned no port"}

  defp outcome({:error, %Error{details: d} = err}, _slug),
    do: {:error, "handler_failed", "the node handler failed: #{d[:status] || err.message}"}

  defp outcome(_, _slug), do: {:error, "handler_failed", "the node handler failed"}

  @doc "The invocation's idempotency key: `sha256(enrollment, node, step_seq)` (hex)."
  @spec idempotency_key(map(), String.t()) :: String.t()
  def idempotency_key(e, node_id) do
    :sha256
    |> :crypto.hash(Enum.join([e.id, node_id, Integer.to_string(e.step_seq)], "|"))
    |> Base.encode16(case: :lower)
  end

  @doc """
  The step result of an invocation outcome: the port's target with `data` at `vars.nodes.<id>.output` and the
  `setVar` effects applied, or the error route.
  """
  @spec result(tuple(), map(), String.t(), map(), map()) :: tuple()
  def result({:ok, %{"port" => port} = r, fx}, n, node_id, e, input) do
    data = r["data"] || %{}
    found = get(e.env_id, n["node"])
    d = (found && found.def) || %{"outputs" => n["outputs"]}

    with :ok <- port(port, d["outputs"]),
         :ok <- data_ok(data, d["output"]),
         {:ok, vars} <- vars(e.vars, node_id, data, fx) do
      {:next, port, (n["ports"] || %{})[port],
       %{vars: vars, detail: %{"input" => input, "data" => data}}}
    else
      {:error, code, msg} -> error(n, node_id, e, code, msg, %{"input" => input, "data" => data})
    end
  end

  def result({:ok, _r, _fx}, n, node_id, e, input),
    do: error(n, node_id, e, "invalid_result", "the node returned no port", %{"input" => input})

  def result({:error, code, msg}, n, node_id, e, input),
    do: error(n, node_id, e, code, msg, %{"input" => input})

  defp port(p, outputs) do
    if p in List.wrap(outputs),
      do: :ok,
      else:
        {:error, "invalid_port",
         "port #{inspect(p)} is not one of #{Enum.join(List.wrap(outputs), ", ")}"}
  end

  defp data_ok(data, schema) do
    cond do
      not is_map(data) ->
        {:error, "invalid_output", "data must be an object"}

      byte_size(Jason.encode!(data)) > @max_data ->
        {:error, "invalid_output", "data exceeds 4 KB"}

      schema == nil ->
        :ok

      true ->
        schema_ok(schema, data)
    end
  end

  defp schema_ok(schema, data) do
    case Schema.validate(schema, data) do
      :ok -> :ok
      {:error, {path, msg}} -> {:error, "invalid_output", String.trim("data#{path} #{msg}")}
    end
  end

  defp vars(vars, node_id, data, fx) do
    nodes = Map.put(vars["nodes"] || %{}, node_id, %{"output" => data})

    vars =
      for %{"t" => "journeys.set_var", "key" => k} = f <- fx,
          is_binary(k) and k != "nodes" and not String.starts_with?(k, "$"),
          reduce: Map.put(vars, "nodes", nodes),
          do: (acc -> Map.put(acc, k, f["value"]))

    if byte_size(Jason.encode!(vars)) <= @max_vars,
      do: {:ok, vars},
      else: {:error, "vars_too_large", "journey vars exceed 16 KB"}
  end

  @doc false
  # the error route: the node's `error` port when it declares one, else the journey's `on_error`
  def error(n, node_id, e, code, msg, detail) do
    detail = Map.put(detail, "error", %{"code" => code, "message" => msg})

    if "error" in List.wrap(n["outputs"]) do
      nodes =
        Map.put(e.vars["nodes"] || %{}, node_id, %{"error" => %{"code" => code, "message" => msg}})

      vars = Map.put(e.vars, "nodes", nodes)
      {:next, "error", (n["ports"] || %{})["error"], %{vars: vars, detail: detail}}
    else
      {:error, "#{code}: #{msg}", detail}
    end
  end
end

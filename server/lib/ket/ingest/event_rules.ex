defmodule Ket.Ingest.EventRules do
  @moduledoc """
  Event send permissions at the edge (owner feedback 2026-12-05, R-45; rules are `Ket.Events.EventPermission`).
  `compile/1` turns a project's enabled rules into the matcher the env config caches (`Ket.Ingest.EnvConfig`,
  reloaded on every rule change), so a batch costs one map lookup per event name when no glob exists.

  The rule of an event: the exact name's, else the matching glob with the longest pattern (`*` matches any run of
  characters; a glob that does not start with `$` never matches a `$`-prefixed built-in). A rule denies when

    1. its `senders` do not list the sender's type (`event_forbidden`);
    2. its `allow` list is set and names none of the sender's ids (`event_forbidden`);
    3. a `required` property is missing, a listed property has another type, or (`additional: false`) a non-`$`
       key is not listed (`event_schema_violation`);
    4. its rate limit is spent for the sender (or the event's distinct id), counted per node
       (`event_rate_limited`).

  A sender is `%{type, ids}`: `type` one of `Ket.Events.EventPermission.senders/0`, `ids` the key, script
  (id and slug) or member ids that name it.
  """
  alias Ket.Ingest.RateLimit

  @type sender :: %{type: String.t(), ids: [String.t()]}
  @type compiled :: %{exact: %{String.t() => map()}, globs: [{Regex.t(), map()}]}
  @type denial :: %{code: atom(), reason: String.t()}

  @doc "The matcher of `rules` (maps or structs with `pattern`, `senders`, `allow`, `schema`, `rate_limit`)."
  @spec compile([map()]) :: compiled()
  def compile(rules) do
    rules = Enum.map(rules, &normalize/1)
    {globs, exact} = Enum.split_with(rules, &String.contains?(&1.pattern, "*"))

    %{
      exact: Map.new(exact, &{&1.pattern, &1}),
      globs:
        globs
        |> Enum.sort_by(&(-String.length(&1.pattern)))
        |> Enum.map(&{glob(&1.pattern), &1})
    }
  end

  defp normalize(r) do
    %{
      pattern: r.pattern,
      senders: r.senders,
      allow: r.allow || [],
      schema: r.schema,
      rate_limit: r.rate_limit
    }
  end

  defp glob(pattern) do
    ~r/\A#{pattern |> Regex.escape() |> String.replace("\\*", ".*")}\z/s
  end

  @doc "True when no rule is set (the edge skips the check)."
  @spec empty?(compiled()) :: boolean()
  def empty?(%{exact: e, globs: g}), do: map_size(e) == 0 and g == []

  @doc "The rule that applies to event `name`, or nil."
  @spec match(compiled(), String.t()) :: map() | nil
  def match(%{exact: exact, globs: globs}, name) do
    case exact do
      %{^name => r} ->
        r

      _ ->
        Enum.find_value(globs, &covering(&1, name))
    end
  end

  defp covering({re, r}, name) do
    if Regex.match?(re, name) and (not builtin?(name) or builtin?(r.pattern)), do: r
  end

  defp builtin?(name), do: String.starts_with?(name, "$")

  @doc """
  Checks one normalized event (`Ket.Ingest` tuple: name at 0, anonymous and app user ids at 2 and 3, the
  properties JSON at 8) from `sender` in env `env_id`: `:ok` or `{:deny, denial}`.
  """
  @spec check(compiled(), String.t(), sender(), tuple()) :: :ok | {:deny, denial()}
  def check(compiled, env_id, sender, ev) do
    case match(compiled, elem(ev, 0)) do
      nil -> :ok
      rule -> run(rule, env_id, sender, ev)
    end
  end

  defp run(rule, env_id, sender, ev) do
    with :ok <- sender_type(rule, sender),
         :ok <- allowlist(rule, sender),
         :ok <- schema(rule.schema, ev) do
      rate(rule, env_id, sender, ev)
    end
  end

  defp sender_type(%{senders: nil}, _sender), do: :ok

  defp sender_type(%{senders: types}, %{type: type}) do
    if type in types,
      do: :ok,
      else: deny(:event_forbidden, "#{type} senders may not send this event")
  end

  defp allowlist(%{allow: []}, _sender), do: :ok

  defp allowlist(%{allow: allow}, sender) do
    if Enum.any?(sender.ids, &(&1 in allow)),
      do: :ok,
      else: deny(:event_forbidden, "this sender is not in the event's allowlist")
  end

  defp schema(nil, _ev), do: :ok

  defp schema(s, ev) do
    props = props(elem(ev, 8))
    types = s["properties"] || %{}
    missing(s, props) || wrong_type(types, props) || extra(s, types, props) || :ok
  end

  defp missing(s, props) do
    case Enum.find(s["required"] || [], &(not Map.has_key?(props, &1))) do
      nil -> nil
      k -> deny(:event_schema_violation, "missing required property #{k}")
    end
  end

  defp wrong_type(types, props) do
    case Enum.find(types, fn {k, t} -> Map.has_key?(props, k) and not type?(props[k], t) end) do
      nil -> nil
      {k, t} -> deny(:event_schema_violation, "property #{k} must be #{t}")
    end
  end

  defp extra(%{"additional" => false}, types, props) do
    case Enum.find(Map.keys(props), &(not builtin?(&1) and not Map.has_key?(types, &1))) do
      nil -> nil
      k -> deny(:event_schema_violation, "property #{k} is not allowed")
    end
  end

  defp extra(_s, _types, _props), do: nil

  defp props(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp props(_), do: %{}

  defp type?(_v, "any"), do: true
  defp type?(v, "string"), do: is_binary(v)
  defp type?(v, "number"), do: is_number(v)
  defp type?(v, "integer"), do: is_integer(v)
  defp type?(v, "boolean"), do: is_boolean(v)
  defp type?(v, "object"), do: is_map(v)
  defp type?(v, "array"), do: is_list(v)
  defp type?(_v, _t), do: false

  defp rate(%{rate_limit: nil}, _env_id, _sender, _ev), do: :ok

  defp rate(%{rate_limit: r, pattern: pattern}, env_id, sender, ev) do
    who =
      if r["by"] == "distinct_id",
        do: Enum.find([elem(ev, 3), elem(ev, 2)], "", &(is_binary(&1) and &1 != "")),
        else: List.first(sender.ids) || sender.type

    n = r["limit"]

    case RateLimit.check_local({:event_rule, env_id, pattern, who}, n / r["window_s"], n) do
      :ok ->
        :ok

      {:error, _} ->
        deny(:event_rate_limited, "rate limit of #{n} per #{r["window_s"]} s reached")
    end
  end

  defp deny(code, reason), do: {:deny, %{code: code, reason: reason}}
end

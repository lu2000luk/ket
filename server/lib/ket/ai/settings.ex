defmodule Ket.AI.Settings do
  @moduledoc """
  Per-environment AI settings (04 §12, §17.1) in the environment's `settings` JSON under `"ai"`, compiled into the
  env AI snapshot (`Ket.AI.Snapshot`, so the proxy reads them with the snapshot's one ETS lookup):

    * `log_level`: `none` | `metadata` (default) | `full` (04 §12.1)
    * `body_retention_days`: 1..3650, default 30 (the `ai_bodies` TTL and the object lifecycle, §12.3)
    * `redact_patterns`: up to 20 custom detectors `{name, pattern}` (`name` `[A-Z][A-Z0-9_]{0,23}`, default
      `CUSTOM`; `pattern` ≤ 200 chars, no backreferences or lookaround: the RE2-safe subset of §12.3)

  `changed/1` drops the env's snapshot on every node after the outermost commit.
  """
  alias Ket.AI.Snapshot
  alias Ket.Error

  @levels ["none", "metadata", "full"]
  @defaults %{"log_level" => "metadata", "body_retention_days" => 30, "redact_patterns" => []}
  @max_patterns 20
  @name ~r/\A[A-Z][A-Z0-9_]{0,23}\z/
  # backreferences, lookaround, named groups, recursion, callouts and inline option changes beyond (?i)
  @unsafe ~r/\\[1-9]|\\[gk]|\(\?(?!:|i\))/

  @doc "The setting keys."
  def keys, do: Map.keys(@defaults)

  @doc "The defaults."
  def defaults, do: @defaults

  @doc "The log levels, lowest first."
  def levels, do: @levels

  @doc "The effective settings of an environment's `settings` JSON (invalid stored values fall back to the defaults)."
  @spec effective(map() | nil) :: map()
  def effective(settings) do
    stored =
      case settings do
        %{"ai" => %{} = s} -> s
        _ -> %{}
      end

    %{
      "log_level" => log_level(stored["log_level"]),
      "body_retention_days" => retention_days(stored["body_retention_days"]),
      "redact_patterns" => stored_patterns(stored["redact_patterns"])
    }
  end

  defp log_level(l) when l in @levels, do: l
  defp log_level(_), do: "metadata"

  defp retention_days(n) when is_integer(n) and n in 1..3650, do: n
  defp retention_days(_), do: 30

  defp stored_patterns(list) do
    case validate_patterns(list || []) do
      {:ok, p} -> p
      {:error, _} -> []
    end
  end

  @doc ~s[Validates custom detectors (strings or `%{name, pattern}`), normalized to `%{"name", "pattern"}`.]
  @spec validate_patterns(term()) :: {:ok, [map()]} | {:error, Error.t()}
  def validate_patterns(list) when is_list(list) and length(list) <= @max_patterns do
    Enum.reduce_while(list, {:ok, []}, fn p, {:ok, acc} ->
      case pattern(p) do
        {:ok, p} -> {:cont, {:ok, [p | acc]}}
        {:error, msg} -> {:halt, {:error, Error.new(:invalid_input, msg)}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  def validate_patterns(_),
    do:
      {:error, Error.new(:invalid_input, "redact_patterns is a list of at most #{@max_patterns}")}

  defp pattern(p) when is_binary(p), do: pattern(%{"name" => "CUSTOM", "pattern" => p})

  defp pattern(%{} = p) do
    name = p["name"] || p[:name] || "CUSTOM"
    re = p["pattern"] || p[:pattern]

    with :ok <- check_name(name),
         :ok <- check_pattern(name, re),
         do: {:ok, %{"name" => name, "pattern" => re}}
  end

  defp pattern(_), do: {:error, "a redact pattern is a string or {name, pattern}"}

  defp check_name(name) when is_binary(name) do
    if name =~ @name, do: :ok, else: check_name(nil)
  end

  defp check_name(_), do: {:error, "a redact pattern name is [A-Z][A-Z0-9_]{0,23}"}

  # an admin-configured pattern, bounded to 200 characters and checked against the RE2-safe subset first
  # sobelow_skip ["DOS.Regex"]
  defp check_pattern(name, re) do
    cond do
      not (is_binary(re) and byte_size(re) in 1..200) ->
        {:error, "a redact pattern is 1..200 characters"}

      re =~ @unsafe ->
        {:error, "redact pattern #{name}: backreferences and lookaround are not allowed"}

      not match?({:ok, _}, :re.compile(re, [:unicode])) ->
        {:error, "redact pattern #{name} does not compile"}

      # an empty match would splice a placeholder in at every position
      :re.run("", re, [:unicode, {:capture, :none}]) == :match ->
        {:error, "redact pattern #{name} matches the empty string"}

      true ->
        :ok
    end
  end

  @doc "Compiled custom detectors `[{name, mp}]` (patterns already validated)."
  @spec compile([map()]) :: [{String.t(), term()}]
  # patterns passed validate_patterns/1 (admin-configured, bounded, RE2-safe subset)
  # sobelow_skip ["DOS.Regex"]
  def compile(patterns) do
    for %{"name" => n, "pattern" => p} <- patterns,
        {:ok, mp} <- [:re.compile(p, [:unicode])],
        do: {n, mp}
  end

  @doc """
  "New catalog models allow direct access" (OD-57, 04 §2.2): the env's override ?? the project's value ?? false.
  Both are `"direct_access_default"` under `"ai"` in that scope's `settings` JSON.
  """
  @spec direct_default(map() | nil, map() | nil) :: boolean()
  def direct_default(project_settings, env_settings) do
    case direct_default_at(env_settings) do
      nil -> direct_default_at(project_settings) || false
      v -> v
    end
  end

  @doc "The direct-access default stored at one scope (a project's or an env's `settings`), nil when unset."
  @spec direct_default_at(map() | nil) :: boolean() | nil
  def direct_default_at(%{"ai" => %{"direct_access_default" => v}}) when is_boolean(v), do: v
  def direct_default_at(_), do: nil

  @doc "`settings` with the direct-access default set to `v` (nil removes it: the scope inherits)."
  @spec put_direct_default(map() | nil, boolean() | nil) :: map()
  def put_direct_default(settings, v), do: put_ai(settings, "direct_access_default", v)

  @templating ~w(off on reject)

  @doc "The \"AI request templating\" modes (04 §15.1): `off` (placeholders stay as sent), `on`, `reject`."
  def templating_modes, do: @templating

  @doc """
  "AI request templating" (04 §15.1, `Ket.AI.PromptTemplating`): the env's override ?? the project's value ?? `off`.
  Both are `"request_templating"` under `"ai"` in that scope's `settings` JSON.
  """
  @spec templating(map() | nil, map() | nil) :: String.t()
  def templating(project_settings, env_settings),
    do: templating_at(env_settings) || templating_at(project_settings) || "off"

  @doc "The templating mode stored at one scope, nil when unset."
  @spec templating_at(map() | nil) :: String.t() | nil
  def templating_at(%{"ai" => %{"request_templating" => v}}) when v in @templating, do: v
  def templating_at(_), do: nil

  @doc "`settings` with the templating mode set to `v` (nil removes it: the scope inherits)."
  @spec put_templating(map() | nil, String.t() | nil) :: map()
  def put_templating(settings, v), do: put_ai(settings, "request_templating", v)

  @doc """
  "Store conversations" (04 §9, owner item 3i): the env's override ?? the project's value ?? true. Both are
  `"store_conversations"` under `"ai"` in that scope's `settings` JSON. Off: no `ai_conversations` rows and no
  `shard_state` entries; a conversation's state lives only in memory at its shard owner for the idle timeout (`Ket.AI.Conversations`).
  """
  @spec store_conversations(map() | nil, map() | nil) :: boolean()
  def store_conversations(project_settings, env_settings) do
    case store_conversations_at(env_settings) do
      nil -> store_conversations_at(project_settings) != false
      v -> v
    end
  end

  @doc "The \"Store conversations\" value stored at one scope, nil when unset."
  @spec store_conversations_at(map() | nil) :: boolean() | nil
  def store_conversations_at(%{"ai" => %{"store_conversations" => v}}) when is_boolean(v), do: v
  def store_conversations_at(_), do: nil

  @doc "`settings` with \"Store conversations\" set to `v` (nil removes it: the scope inherits)."
  @spec put_store_conversations(map() | nil, boolean() | nil) :: map()
  def put_store_conversations(settings, v), do: put_ai(settings, "store_conversations", v)

  defp put_ai(settings, key, v) do
    settings = settings || %{}

    ai =
      case settings do
        %{"ai" => %{} = ai} -> ai
        _ -> %{}
      end

    Map.put(settings, "ai", if(v == nil, do: Map.delete(ai, key), else: Map.put(ai, key, v)))
  end

  @doc "After the outermost commit: the env's AI snapshot (and so these settings) reloads on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Ket.Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)
    :ok
  end
end

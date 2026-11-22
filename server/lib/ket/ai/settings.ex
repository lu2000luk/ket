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
      "log_level" =>
        if(stored["log_level"] in @levels, do: stored["log_level"], else: "metadata"),
      "body_retention_days" =>
        case stored["body_retention_days"] do
          n when is_integer(n) and n in 1..3650 -> n
          _ -> 30
        end,
      "redact_patterns" =>
        case validate_patterns(stored["redact_patterns"] || []) do
          {:ok, p} -> p
          {:error, _} -> []
        end
    }
  end

  @doc "Validates custom detectors (strings or `%{name, pattern}`), normalized to `%{\"name\", \"pattern\"}`."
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

    cond do
      not (is_binary(name) and name =~ @name) ->
        {:error, "a redact pattern name is [A-Z][A-Z0-9_]{0,23}"}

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
        {:ok, %{"name" => name, "pattern" => re}}
    end
  end

  defp pattern(_), do: {:error, "a redact pattern is a string or {name, pattern}"}

  @doc "Compiled custom detectors `[{name, mp}]` (patterns already validated)."
  @spec compile([map()]) :: [{String.t(), term()}]
  def compile(patterns) do
    for %{"name" => n, "pattern" => p} <- patterns,
        {:ok, mp} <- [:re.compile(p, [:unicode])],
        do: {n, mp}
  end

  @doc "After the outermost commit: the env's AI snapshot (and so these settings) reloads on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Ket.Repo.after_commit(fn -> Ket.AI.Snapshot.flush(env_id, nil) end)
    :ok
  end
end

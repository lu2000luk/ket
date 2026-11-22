defmodule Ket.Crashes.Grouping.Rules do
  @moduledoc """
  Per-environment grouping configuration (06 §2.6 v1 additions, §2.7.1 ownership), stored in the environment's
  `settings` JSON under `"crash_grouping"`:

    * `fingerprint_rules`: `[%{"match" => m, "fingerprint" => [component]}]`, first match wins; `m` holds any of
      `type` (exact), `value_regex`, `path_glob`, `function_glob` (any frame), `tag` (`"key=value"`); components may
      use `{{ default }}`, `{{ type }}`, `{{ value }}`, `{{ transaction }}`, `{{ level }}`.
    * `stack_rules`: `[%{"match" => %{path_glob?, function_glob?, package?}, "action" => "+app" | "-app" |
      "-group"}]`, first match per frame wins.
    * `ownership_rules`: `[%{"match" => %{path_glob?, url_glob?, tag?, type?}, "assignee" => "mem_..."}]`: the first
      match assigns a new issue (`Ket.Crashes.IssueWriter`).

  Globs: `**` any characters, `*` and `?` within one path segment. At most 100 rules per list. Rule changes apply to
  new occurrences only (history is not regrouped).

  `get/1` is what the pipeline reads: the compiled rules plus the merge map (`issue_fingerprints`: fingerprint hex →
  target issue), cached per node for 10 s and cleared at once on every node by `changed/1` (PubSub; the table is
  owned by `Ket.Crashes.Janitor` on edge nodes, elsewhere every read goes to the app DB).
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Crashes.IssueFingerprint
  alias Ket.Error

  @key "crash_grouping"
  @max_rules 100
  @max_components 10
  @max_string 500
  @table :ket_crash_grouping
  @topic "ket:crash_grouping"
  @ttl_ms 10_000
  @max_merges 10_000
  @actions ~w(+app -app -group)
  @empty %{fingerprint: [], stack: [], ownership: []}

  @kinds %{
    fingerprint: {"fingerprint_rules", ~w(type value_regex path_glob function_glob tag)},
    stack: {"stack_rules", ~w(path_glob function_glob package)},
    ownership: {"ownership_rules", ~w(path_glob url_glob tag type)}
  }

  @doc "The stored rule lists of an environment's `settings` JSON (`%{\"fingerprint_rules\" => [...], ...}`)."
  @spec stored(map() | nil) :: map()
  def stored(settings) do
    s =
      case settings do
        %{@key => %{} = s} -> s
        _ -> %{}
      end

    Map.new(@kinds, fn {_, {k, _}} -> {k, list(s[k])} end)
  end

  @doc "`settings` with the stored lists replaced by `stored` (only the given keys)."
  @spec put(map() | nil, map()) :: map()
  def put(settings, stored) do
    settings = settings || %{}
    Map.put(settings, @key, Map.merge(stored(settings), stored))
  end

  @doc "Validates one rule list (`:fingerprint`, `:stack`, `:ownership`): `{:ok, normalized}` or an error."
  @spec validate(atom(), term()) :: {:ok, [map()]} | {:error, Error.t()}
  def validate(kind, rules) when is_list(rules) and length(rules) <= @max_rules do
    {name, keys} = Map.fetch!(@kinds, kind)

    rules
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {r, i}, {:ok, acc} ->
      case rule(kind, r, keys) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        {:error, msg} -> {:halt, {:error, invalid("#{name}[#{i}]: #{msg}")}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  def validate(kind, _rules) do
    {name, _} = Map.fetch!(@kinds, kind)
    {:error, invalid("#{name} must be a list of at most #{@max_rules} rules")}
  end

  defp invalid(msg), do: Error.new(:invalid_input, msg)

  defp rule(kind, %{} = r, keys) do
    r = Map.new(r, fn {k, v} -> {to_string(k), v} end)
    m = Map.new(r["match"] || %{}, fn {k, v} -> {to_string(k), v} end)

    with :ok <- match_keys(m, keys),
         :ok <- compiles(m),
         {:ok, rest} <- body(kind, r) do
      {:ok, Map.put(rest, "match", m)}
    end
  end

  defp rule(_kind, _r, _keys), do: {:error, "a rule must be an object"}

  defp match_keys(m, keys) do
    cond do
      m == %{} ->
        {:error, "match needs at least one of #{Enum.join(keys, ", ")}"}

      (extra = Map.keys(m) -- keys) != [] ->
        {:error, "unknown match keys #{inspect(extra)}"}

      not Enum.all?(m, fn {_, v} -> is_binary(v) and v != "" and byte_size(v) <= @max_string end) ->
        {:error, "match values must be non-empty strings of at most #{@max_string} bytes"}

      is_binary(m["tag"]) and not String.contains?(m["tag"], "=") ->
        {:error, "tag must be key=value"}

      true ->
        :ok
    end
  end

  # value_regex is written by a trusted admin (R-1), at most 500 bytes; matched inputs are capped at 1 KiB
  # sobelow_skip ["DOS.Regex"]
  defp compiles(%{"value_regex" => re}) do
    case Regex.compile(re) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, "value_regex does not compile"}
    end
  end

  defp compiles(_), do: :ok

  defp body(:fingerprint, %{"fingerprint" => [_ | _] = fp})
       when length(fp) <= @max_components do
    if Enum.all?(fp, &(is_binary(&1) and &1 != "" and byte_size(&1) <= 200)),
      do: {:ok, %{"fingerprint" => fp}},
      else: {:error, "fingerprint components must be non-empty strings of at most 200 bytes"}
  end

  defp body(:fingerprint, _),
    do: {:error, "fingerprint must be a list of 1..#{@max_components} strings"}

  defp body(:stack, %{"action" => a}) when a in @actions, do: {:ok, %{"action" => a}}
  defp body(:stack, _), do: {:error, "action must be one of #{Enum.join(@actions, ", ")}"}

  defp body(:ownership, %{"assignee" => a}) when is_binary(a) do
    case Ket.ID.decode(a, "mem") do
      {:ok, _} -> {:ok, %{"assignee" => a}}
      :error -> {:error, "assignee must be a member id (mem_...)"}
    end
  end

  defp body(:ownership, _), do: {:error, "assignee must be a member id (mem_...)"}

  @doc "Compiles stored lists (`stored/1`) into what `Ket.Crashes.Grouping.group/2` and `owner/2` take."
  @spec compile(map()) :: %{fingerprint: list(), stack: list(), ownership: list()}
  def compile(stored) do
    %{
      fingerprint:
        for(
          r <- list(stored["fingerprint_rules"]),
          m = matcher(r["match"]),
          do: %{match: m, fingerprint: r["fingerprint"]}
        ),
      stack:
        for(
          r <- list(stored["stack_rules"]),
          m = matcher(r["match"]),
          do: %{match: m, action: r["action"]}
        ),
      ownership:
        for(
          r <- list(stored["ownership_rules"]),
          m = matcher(r["match"]),
          do: %{match: m, assignee: r["assignee"]}
        )
    }
  end

  # stored rules were validated on write; one that no longer compiles is skipped
  defp matcher(%{} = m) do
    Enum.reduce_while(m, %{}, fn {k, v}, acc ->
      case compile_key(k, v) do
        {:ok, key, value} -> {:cont, Map.put(acc, key, value)}
        :error -> {:halt, nil}
      end
    end)
  end

  defp matcher(_), do: nil

  defp compile_key("type", v), do: {:ok, :type, v}

  defp compile_key("tag", v) do
    case String.split(v, "=", parts: 2) do
      [k, val] -> {:ok, :tag, {k, val}}
      _ -> :error
    end
  end

  # value_regex is written by a trusted admin (R-1) and was validated on write
  # sobelow_skip ["DOS.Regex"]
  defp compile_key("value_regex", v) do
    case Regex.compile(v) do
      {:ok, re} -> {:ok, :value, re}
      _ -> :error
    end
  end

  defp compile_key("path_glob", v), do: {:ok, :path, glob(v)}
  defp compile_key("function_glob", v), do: {:ok, :function, glob(v)}
  defp compile_key("package", v), do: {:ok, :package, glob(v)}
  defp compile_key("url_glob", v), do: {:ok, :url, glob(v)}
  defp compile_key(_, _), do: :error

  @doc "A glob as an anchored regex: `**` any characters, `*` any but `/`, `?` one character but `/`."
  @spec glob(String.t()) :: Regex.t()
  # every literal part of the glob is escaped; only `.*`, `[^/]*` and `[^/]` are generated
  # sobelow_skip ["DOS.Regex"]
  def glob(g) do
    body =
      g
      |> String.split("**")
      |> Enum.map_join(".*", fn part ->
        part
        |> String.split("*")
        |> Enum.map_join("[^/]*", fn p ->
          p |> String.split("?") |> Enum.map_join("[^/]", &Regex.escape/1)
        end)
      end)

    Regex.compile!("\\A" <> body <> "\\z")
  end

  @doc "The member id the first matching ownership rule names for `event`, or nil."
  @spec owner(map(), map()) :: String.t() | nil
  def owner(%{ownership: rules}, event) do
    Enum.find_value(rules, fn %{match: m, assignee: a} -> if owns?(m, event), do: a end)
  end

  defp owns?(m, event) do
    x = List.last(list(event["exception"])) || %{}
    frames = for e <- list(event["exception"]), f <- frames(e), do: f

    Enum.all?([
      m[:type] == nil or m.type == x["type"],
      re?(m[:url], get_in(event, ["request", "url"])),
      m[:tag] == nil or tag?(event["tags"], m.tag),
      m[:path] == nil or Enum.any?(frames, &re?(m.path, &1["filename"] || &1["abs_path"]))
    ])
  end

  defp re?(nil, _value), do: true

  # capped like `Ket.Crashes.Grouping` rule inputs: globs on 8 KiB attacker strings backtrack polynomially
  defp re?(re, value), do: Regex.match?(re, String.slice(value || "", 0, 1024))

  defp tag?(%{} = tags, {k, v}), do: tags[k] == v
  defp tag?(_tags, _kv), do: false

  defp frames(%{"stacktrace" => %{"frames" => fs}}) when is_list(fs), do: fs
  defp frames(_), do: []

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  # -- the per-node cache

  @doc """
  `%{rules: compiled, merges: %{fingerprint_hex => issue_id}}` of `env_id`, cached per node for 10 s. App DB
  unreachable: no rules and no merges, cached for 2 s.
  """
  @spec get(String.t()) :: %{rules: map(), merges: map()}
  def get(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {v, expires} when expires > now -> v
      _ -> load(env_id, now)
    end
  end

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, v, expires}] -> {v, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now) do
    rules =
      case Ket.Tenancy.get_environment(env_id) do
        nil -> @empty
        env -> compile(stored(env.settings))
      end

    put_cache(env_id, %{rules: rules, merges: merges(env_id)}, now + @ttl_ms)
  rescue
    e ->
      Logger.warning("crash grouping rules of #{env_id} unavailable: #{Exception.message(e)}")
      put_cache(env_id, %{rules: @empty, merges: %{}}, now + 2_000)
  end

  defp merges(env_id) do
    from(f in IssueFingerprint,
      where: f.env_id == ^env_id,
      select: {f.fingerprint, f.issue_id},
      limit: @max_merges
    )
    |> Ket.Repo.all()
    |> Map.new()
  end

  defp put_cache(env_id, v, expires) do
    :ets.insert(@table, {env_id, v, expires})
    v
  rescue
    ArgumentError -> v
  end

  @doc false
  def create, do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc false
  def topic, do: @topic

  @doc "Drops the cached rules of `env_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: clears `env_id`'s cached rules and merges on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Ket.Repo.after_commit(fn ->
      invalidate(env_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:crash_grouping, env_id})
    end)
  end
end

defmodule Ket.AI.SemanticCache do
  @moduledoc """
  The semantic response cache (04 §8.8, §25.8, #167). Opt-in per alias: the env mapping's
  `response_cache.semantic` (`validate/1`):

    * `enabled` (default false), `threshold` (cosine similarity, default 0.95), `ttl_s` (default 3600, ≤ 30 days)
    * `scope`: `user` (default; one cache per end user: for a server key (`sk`) the `ket-user-id` header, the
      body's `user`, `safety_identifier` or `metadata.user_id`, a request without one bypasses; for an end-user
      key (`vk`) the key itself, since its holder is untrusted and may claim any id) or `shared` (env-wide)
    * `embedding_model` (default `ket-embedder`): an env `embedding` alias (or `<provider>/<model>`) that embeds the
      last user message, through `Ket.AI.Internal`
    * `multi_turn` (default false: a request with more than one user turn bypasses), `allow_tools` (default false:
      a request with tools bypasses), `allow_high_temperature` (default false: `temperature` > 0.5, or no
      `temperature` (provider default 1.0), bypasses). A request with images, files, audio or documents bypasses
    * `lookup_timeout_ms` (default 25: the ClickHouse search deadline, after which it misses), `embed_timeout_ms`
      (default 2000)

  Partition (`plan/4`): sha256 of the env, provider, upstream model, format, stream flag, the scope's user, the
  body without its turns and Ket-dropped fields (so tools, system prompt and params must match) and every turn
  before the last user message; the vector is the last user message's. A lookup takes the most similar live row of
  the partition (`ai_semantic_cache` in ClickHouse, exact `cosineDistance`); at or above the threshold it is a hit
  and the stored response is replayed like an exact hit. Values are the same as `Ket.AI.Cache` values.

  The request header `ket-cache: off` skips both caches; `ket-cache: on;semantic=off` keeps only the exact one.
  Results count in `Ket.AI.Cache.stats/1` (`semantic_hits`, `semantic_misses`, `semantic_writes`).
  """
  alias Ket.AI.{Cache, Internal, Text}
  alias Ket.Error

  @table "ai_semantic_cache"
  @entry_max 256 * 1024
  @max_ttl_s 30 * 86_400
  @dropped ~w(user metadata stream_options session_id safety_identifier prompt_cache_key)
  @turn_roots ~w(messages input instructions system contents systemInstruction)
  @keys ~w(enabled threshold ttl_s scope embedding_model multi_turn allow_tools allow_high_temperature
    lookup_timeout_ms embed_timeout_ms)

  @defaults %{
    "enabled" => false,
    "threshold" => 0.95,
    "ttl_s" => 3600,
    "scope" => "user",
    "embedding_model" => "ket-embedder",
    "multi_turn" => false,
    "allow_tools" => false,
    "allow_high_temperature" => false,
    "lookup_timeout_ms" => 25,
    "embed_timeout_ms" => 2000
  }

  @doc "Validates an alias's `response_cache.semantic` object (string keys); `{:ok, c}` keeps what was given."
  @spec validate(term()) :: {:ok, map()} | {:error, String.t()}
  def validate(%{} = c) do
    case Enum.find(checks(), fn {ok?, _msg} -> not ok?.(c) end) do
      nil -> {:ok, c}
      {_ok?, msg} -> {:error, msg}
    end
  end

  def validate(_), do: {:error, "response_cache.semantic is an object"}

  @bools ~w(enabled multi_turn allow_tools allow_high_temperature)

  # {passes?, error}, checked in order
  defp checks do
    [
      {&(Map.keys(&1) -- @keys == []), "response_cache.semantic takes #{Enum.join(@keys, ", ")}"},
      {fn c -> not Enum.any?(@bools, &(Map.has_key?(c, &1) and not is_boolean(c[&1]))) end,
       "response_cache.semantic: #{Enum.join(@bools, ", ")} are booleans"},
      {&number_in?(&1["threshold"], 0, 1),
       "response_cache.semantic.threshold is a number from 0 to 1"},
      {&int_in?(&1["ttl_s"], 1, @max_ttl_s),
       "response_cache.semantic.ttl_s is 1 to #{@max_ttl_s}"},
      {&(Map.get(&1, "scope", "user") in ["user", "shared"]),
       "response_cache.semantic.scope is user or shared"},
      {&model_name?(&1["embedding_model"]),
       "response_cache.semantic.embedding_model is a model name"},
      {&int_in?(&1["lookup_timeout_ms"], 1, 5000),
       "response_cache.semantic.lookup_timeout_ms is 1 to 5000"},
      {&int_in?(&1["embed_timeout_ms"], 100, 30_000),
       "response_cache.semantic.embed_timeout_ms is 100 to 30000"}
    ]
  end

  defp model_name?(nil), do: true
  defp model_name?(m), do: is_binary(m) and byte_size(m) in 1..512

  defp number_in?(nil, _, _), do: true
  defp number_in?(n, lo, hi), do: is_number(n) and n >= lo and n <= hi
  defp int_in?(nil, _, _), do: true
  defp int_in?(n, lo, hi), do: is_integer(n) and n >= lo and n <= hi

  @doc "The effective settings of a routed target (defaults filled), or nil when its alias has not opted in."
  @spec settings(map()) :: map() | nil
  def settings(%{mapping: %{response_cache: %{"semantic" => %{"enabled" => true} = c}}}),
    do: Map.merge(@defaults, c)

  def settings(_target), do: nil

  @doc """
  The lookup plan of a decoded chat request routed to `t`: nil (not opted in, or not a chat call),
  `{:bypass, reason}`, or `%{cfg, partition, text, user, ttl_ms}`. `user` is the request's end-user id or nil.
  """
  @spec plan(map(), map(), String.t(), String.t() | nil) :: nil | {:bypass, String.t()} | map()
  def plan(req, t, env_id, user) do
    with %{} = cfg <- settings(t),
         true <- (req.kind == :chat and req.op == :chat and is_map(req.body)) || nil do
      body = req.body
      turns = Text.turns(req.format, body)
      {before, last} = split_last_user(turns)
      users = Enum.count(turns, &(elem(&1, 0) == :user))

      case bypass_reason(cfg, body, users, user, last) do
        nil -> ready(cfg, req, t, env_id, user, body, before, last)
        why -> {:bypass, why}
      end
    end
  end

  # the first reason this request skips the semantic cache, or nil
  defp bypass_reason(cfg, body, users, user, last) do
    Enum.find_value(
      [
        {last in [nil, ""], "no user message"},
        {multi?(body), "n > 1"},
        {tools?(body) and not cfg["allow_tools"], "the request has tools"},
        {media?(Map.take(body, @turn_roots)), "non-text content"},
        {hot?(body) and not cfg["allow_high_temperature"], "temperature > 0.5"},
        {users > 1 and not cfg["multi_turn"], "more than one user turn"},
        {cfg["scope"] == "user" and user in [nil, ""], "no end-user id (scope user)"}
      ],
      fn {hit?, why} -> if hit?, do: why end
    )
  end

  defp ready(cfg, req, t, env_id, user, body, before, last) do
    scope_user = if cfg["scope"] == "user", do: user, else: ""
    rest = body |> Map.drop(@dropped ++ @turn_roots) |> canonical()

    bin =
      :erlang.term_to_binary({req.format, req.stream, scope_user, rest, before}, [:deterministic])

    partition =
      :crypto.hash(:sha256, [env_id, 0, t.provider.id, 0, t.upstream_model, 0, bin])
      |> Base.encode16(case: :lower)

    %{
      cfg: cfg,
      partition: partition,
      # shortcut: the embedded text is capped at 8192 characters, enough for any embedder's context window
      text: String.slice(last, 0, 8192),
      user: scope_user,
      read: true,
      ttl_ms: cfg["ttl_s"] * 1000
    }
  end

  defp split_last_user(turns) do
    case turns |> Enum.reverse() |> Enum.split_while(&(elem(&1, 0) != :user)) do
      {_after, [{:user, text} | before]} -> {Enum.reverse(before), text}
      _ -> {turns, nil}
    end
  end

  defp multi?(body) do
    n = body["n"] || get_in(body, ["generationConfig", "candidateCount"])
    is_integer(n) and n > 1
  end

  defp tools?(body), do: Enum.any?(["tools", "functions"], &(body[&1] not in [nil, []]))

  # an absent temperature is the provider default (1.0 on OpenAI, Anthropic and Gemini), so it counts as hot
  defp hot?(body) do
    t = body["temperature"] || get_in(body, ["generationConfig", "temperature"])
    not is_number(t) or t > 0.5
  end

  # images, files, audio and documents are invisible to the text partition and vector, so such requests bypass
  @media_keys ~w(image_url input_image file_id file_data file_url inline_data inlineData fileData
    file_uri fileUri input_audio source url data image audio)
  @media_types ~w(image image_url input_image input_file file document input_audio audio)

  defp media?(%{} = m),
    do: m["type"] in @media_types or Enum.any?(m, fn {k, v} -> k in @media_keys or media?(v) end)

  defp media?(l) when is_list(l), do: Enum.any?(l, &media?/1)
  defp media?(_), do: false

  defp canonical(%{} = m), do: m |> Enum.map(fn {k, v} -> {k, canonical(v)} end) |> Enum.sort()
  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v

  @doc """
  Embeds the plan's text and searches its partition. `who` is `%{org_id, env_id}`. Returns `{:hit, value,
  similarity, vector}`, `{:miss, vector}` (below the threshold or nothing stored), `{:timeout, vector}` (the search
  missed its deadline) or `{:error, reason}` (the embedding failed: nothing can be stored either).
  """
  @spec lookup(map(), map(), map()) ::
          {:hit, map(), float(), [float()]}
          | {:miss | :timeout, [float()]}
          | {:error, Error.t()}
  def lookup(plan, snap, who) do
    c = plan.cfg
    threshold = c["threshold"]

    case Internal.embed(
           snap,
           Map.put(who, :purpose, "semantic_cache"),
           c["embedding_model"],
           [plan.text],
           c["embed_timeout_ms"]
         ) do
      # `ket-cache: refresh` (plan `read: false`): embed for the write, never answer from the cache
      {:ok, [vector]} when :erlang.map_get(:read, plan) == false ->
        {:miss, vector}

      {:ok, [vector]} ->
        task = Task.async(fn -> search(who.env_id, plan.partition, vector) end)

        case Task.yield(task, c["lookup_timeout_ms"]) || Task.shutdown(task, :brutal_kill) do
          {:ok, {:ok, value, sim}} when sim >= threshold -> {:hit, value, sim, vector}
          {:ok, _} -> {:miss, vector}
          _ -> {:timeout, vector}
        end

      {:error, _} = e ->
        e
    end
  end

  @doc false
  # the most similar live row of the partition: {:ok, value, similarity} | :none | {:error, _}
  def search(env_id, partition, vector) do
    sql = """
    SELECT value, 1 - cosineDistance(embedding, {v:Array(Float32)}) AS sim
    FROM #{@table}
    WHERE env_id = toUUID({env:String}) AND partition = {p:String} AND expires_at > now64(3)
      AND length(embedding) = {d:UInt32}
    ORDER BY sim DESC
    LIMIT 1
    """

    params = %{"v" => vector, "env" => uuid(env_id), "p" => partition, "d" => length(vector)}

    case Ket.Analytics.query({sql, params}, conn: conn(:read)) do
      {:ok, %{rows: [[value, sim]]}} when is_number(sim) -> decode(value, sim)
      {:ok, _} -> :none
      {:error, e} -> {:error, e}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, e -> {:error, e}
  end

  # `value` is Ket's own encoding of a cache value, read back from its table, and decoded with [:safe]
  # sobelow_skip ["Misc.BinToTerm"]
  defp decode(value, sim) do
    {:ok,
     :erlang.binary_to_term(IO.iodata_to_binary(:zstd.decompress(Base.decode64!(value))), [:safe]),
     sim}
  rescue
    _ -> :none
  end

  @doc """
  Stores `value` (a `Ket.AI.Cache` value) for the plan's partition and `vector`, in the background. `model` is the
  requested name (for `purge/2`). Values over 256 KB are not stored. Each write ends with the telemetry event
  `[:ket, :ai, :semantic_cache, :store]` (`bytes`; `env_id`, `result` `:ok | :error`).
  """
  @spec store(map(), [float()], String.t(), String.t() | nil, map()) :: :ok
  def store(plan, vector, env_id, model, value) do
    bin = :erlang.term_to_binary(value)

    if byte_size(bin) <= @entry_max do
      Task.start(fn ->
        result = insert(plan, vector, env_id, model, bin)

        :telemetry.execute([:ket, :ai, :semantic_cache, :store], %{bytes: byte_size(bin)}, %{
          env_id: env_id,
          result: if(result == :ok, do: :ok, else: :error)
        })
      end)

      Cache.count(env_id, :semantic_write)
    end

    :ok
  end

  @doc false
  def insert(plan, vector, env_id, model, bin) do
    sql = """
    INSERT INTO #{@table} (env_id, partition, model, app_user_id, embedding, value, created_at, expires_at)
    SELECT toUUID({env:String}), {p:String}, {m:String}, {u:String}, {v:Array(Float32)}, {val:String}, now64(3),
      now64(3) + toIntervalMillisecond({ttl:UInt64})
    """

    params = %{
      "env" => uuid(env_id),
      "p" => plan.partition,
      "m" => model || "",
      "u" => plan.user || "",
      "v" => vector,
      "val" => Base.encode64(IO.iodata_to_binary(:zstd.compress(bin))),
      "ttl" => plan.ttl_ms
    }

    case Ket.Analytics.query({sql, params}, conn: conn(:write)) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, e -> {:error, e}
  end

  @doc "Deletes the env's stored rows (all, or those of requested model name `model`). `:ok` or `{:error, _}`."
  @spec purge(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def purge(env_id, model) do
    {where, params} =
      if model,
        do: {" AND model = {m:String}", %{"env" => uuid(env_id), "m" => model}},
        else: {"", %{"env" => uuid(env_id)}}

    sql = "DELETE FROM #{@table} WHERE env_id = toUUID({env:String})" <> where

    case Ket.Analytics.query({sql, params},
           conn: conn(:write),
           settings: [lightweight_deletes_sync: 2]
         ) do
      {:ok, _} -> :ok
      {:error, e} -> {:error, e}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, e -> {:error, e}
  end

  # `config :ket, Ket.AI.SemanticCache, read: pool, write: pool` (tests point them at a throwaway database)
  defp conn(:read), do: Application.get_env(:ket, __MODULE__, [])[:read] || :read
  defp conn(:write), do: Application.get_env(:ket, __MODULE__, [])[:write] || :write

  defp uuid(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    Ecto.UUID.cast!(bin)
  end
end

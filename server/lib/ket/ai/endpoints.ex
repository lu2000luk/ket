defmodule Ket.AI.Endpoints do
  @moduledoc """
  Endpoint stats, provider status and generation stats (04 §25.4), in OpenRouter's shapes where OpenRouter has one:

    * `endpoints/4`: `GET /ai/v1/models/{model}/endpoints` (OpenRouter's `/models/{author}/{slug}/endpoints`):
      the model (an alias or a `<provider>/<model>` direct name the key may use) and one entry per target with
      price, context, supported parameters, health `status` and the last 30 minutes' uptime, latency (TTFT) and
      throughput. Ket's own figures (30 days too, health, incidents, weights) sit under `ket`.
    * `generation/2`: `GET /ai/v1/generation?id=air_…` (OpenRouter's `/generation`): one request row's tokens,
      cost, cache discount, latency, provider and attempts.
    * `status/2`: Op `ai_status.get`: per provider and target health, uptime and incidents (breaker-open periods).

  Uptime and latency come from the `ai_requests` rows (`Ket.AI.Observe.Read.endpoint_stats/4`, 5-minute buckets
  over 30 days), health and incidents from `Ket.AI.Router.Health` on this node. Requests logged at level `none`
  have no row, so they are not in the stats. A ClickHouse failure leaves the stats null; health still answers.
  """
  alias Ket.AI.{Catalog, Cost, Snapshot}
  alias Ket.AI.Observe.Read
  alias Ket.AI.Router.Health

  @params_by_cap %{
    "tools" => ["tools", "tool_choice", "parallel_tool_calls"],
    "json_schema" => ["response_format", "structured_outputs"],
    "reasoning" => ["reasoning", "include_reasoning"],
    "sampling_params" => [
      "temperature",
      "top_p",
      "top_k",
      "stop",
      "seed",
      "frequency_penalty",
      "presence_penalty"
    ]
  }

  @doc """
  The endpoints of `model` in `env_id` for a key of `key_kind` (same resolution as a request:
  `Ket.AI.Snapshot.resolve/3`). Opts: `now_ms`, `conn` (ClickHouse). `{:ok, %{"data" => …}}`.
  """
  @spec endpoints(String.t(), String.t(), atom(), keyword()) ::
          {:ok, map()} | {:error, Ket.Error.t()}
  def endpoints(env_id, model, key_kind, opts \\ []) do
    snap = Snapshot.get(env_id)

    with {:ok, targets} <- Snapshot.resolve(snap, model, key_kind) do
      now = opts[:now_ms] || System.os_time(:millisecond)

      stats =
        if key_kind == :sk,
          do: stats(env_id, targets, now, opts),
          else: cached_stats(env_id, targets, now, opts)

      entries = Enum.map(targets, &{&1, data(snap, &1)})
      a = Map.get(Map.get(snap, :aliases, %{}), model)
      {:ok, %{"data" => model_data(env_id, model, a, entries, stats, key_kind)}}
    end
  end

  defp model_data(env_id, model, a, [{_, first} | _] = entries, stats, key_kind) do
    %{
      "id" => model,
      "name" => (a && model) || first["name"] || model,
      "created" => 0,
      "description" => (a && a.usage_description) || "",
      "architecture" => architecture(first, (a && a.kind) || Catalog.kind(first)),
      "endpoints" => Enum.map(entries, &client_endpoint(env_id, &1, stats, key_kind))
    }
  end

  defp client_endpoint(env_id, {t, d}, stats, key_kind) do
    e = endpoint(env_id, t, d, Map.get(stats, {t.provider.id, t.upstream_model}, %{}))

    # Ket's internals (provider ids, weights, breaker state, volumes) are for sk keys and the Op only
    if key_kind == :sk, do: e, else: Map.delete(e, "ket")
  end

  # vk keys are held by end users: their stats come from a 30 s per-node cache (the Decide cache, LRU-bounded) so a
  # loop cannot drive 30-day ClickHouse scans
  @stats_ttl_ms 30_000

  defp cached_stats(env_id, targets, now, opts) do
    key = {:endpoint_stats, env_id, Enum.map(targets, &{&1.provider.id, &1.upstream_model})}

    case Cachex.get(:ket_ai_decide, key) do
      {:ok, %{} = hit} ->
        hit

      _ ->
        s = stats(env_id, targets, now, opts)
        Cachex.put(:ket_ai_decide, key, s, expire: @stats_ttl_ms)
        s
    end
  rescue
    _ -> stats(env_id, targets, now, opts)
  end

  defp stats(env_id, targets, now, opts) do
    keys = targets |> Enum.map(&{&1.provider.id, &1.upstream_model}) |> Enum.uniq()
    read_stats(env_id, keys, now, opts)
  end

  defp read_stats(env_id, keys, now, opts) do
    case Read.endpoint_stats(env_id, keys, now, ch_opts(opts)) do
      {:ok, s} -> s
      {:error, _} -> %{}
    end
  end

  defp data(snap, t) do
    case Catalog.entry(t.provider, t.upstream_model, Map.get(snap, :overrides, %{})) do
      %{data: d} -> d
      nil -> %{}
    end
  end

  @input_modalities [{"vision", "image"}, {"pdf", "file"}, {"audio", "audio"}]

  defp architecture(d, kind) do
    caps = d["capabilities"] || []

    input = ["text" | for({cap, m} <- @input_modalities, cap in caps, do: m)]
    output = output_modalities(kind)

    %{
      "tokenizer" => d["tokenizer"],
      "instruct_type" => nil,
      "modality" => Enum.join(input, "+") <> "->" <> Enum.join(output, "+"),
      "input_modalities" => input,
      "output_modalities" => output
    }
  end

  defp output_modalities(:image), do: ["image"]
  defp output_modalities(:video), do: ["video"]
  defp output_modalities(:tts), do: ["audio"]
  defp output_modalities(:embedding), do: ["embeddings"]
  defp output_modalities(:rerank), do: ["scores"]
  defp output_modalities(_), do: ["text"]

  defp endpoint(env_id, t, d, s) do
    p = t.provider
    key = Health.key(env_id, t)
    m30 = s["30m"] || %{}
    name = p.name || p.slug

    %{
      "name" => "#{name} | #{t.upstream_model}",
      "model_name" => d["name"] || t.upstream_model,
      "context_length" => d["context_window"],
      "pricing" => pricing(d),
      "provider_name" => name,
      "tag" => p.slug,
      "quantization" => d["quantization"],
      "max_completion_tokens" => d["max_output"],
      "max_prompt_tokens" => nil,
      "supported_parameters" => supported_parameters(d),
      "status" => status_code(key),
      "uptime_last_30m" => m30[:uptime],
      "supports_implicit_caching" => d["cache_mode"] in ["implicit", "automatic"],
      "latency_last_30m" => m30[:ttft_ms],
      "throughput_last_30m" => m30[:throughput],
      "ket" => %{
        "provider_id" => p.id,
        "upstream_model" => t.upstream_model,
        "usable" => p.usable,
        "weight" => Map.get(t, :weight, 100),
        "priority" => Map.get(t, :priority, 0),
        "health" => health(key),
        "last_30m" => window(m30),
        "last_30d" => window(s["30d"] || %{})
      }
    }
  end

  defp window(w),
    do: %{
      "requests" => w[:requests] || 0,
      "errors" => w[:errors] || 0,
      "uptime" => w[:uptime],
      "latency_ms" => w[:latency_ms],
      "ttft_ms" => w[:ttft_ms],
      "throughput" => w[:throughput]
    }

  # OpenRouter's prices: USD per token (or per request / image / search) as decimal strings
  defp pricing(d) do
    %{
      "prompt" => per_token(d["price_input"]),
      "completion" => per_token(d["price_output"]),
      "request" => per_unit(d["price_request"]),
      "image" => per_unit(d["price_image"]),
      "web_search" => per_unit(d["price_search_unit"]),
      "internal_reasoning" => per_token(d["price_output"]),
      "input_cache_read" => per_token(d["price_cache_read"]),
      "input_cache_write" => per_token(d["price_cache_write_5m"]),
      "discount" => 0
    }
  end

  defp per_token(v), do: dec(v, 1_000_000_000_000)
  defp per_unit(v), do: dec(v, 1_000_000)

  defp dec(v, div) when is_integer(v) and v > 0,
    do:
      Decimal.new(v)
      |> Decimal.div(Decimal.new(div))
      |> Decimal.normalize()
      |> Decimal.to_string(:normal)

  defp dec(_v, _div), do: "0"

  defp supported_parameters(d) do
    caps = d["capabilities"] || []
    base = ["max_tokens"] ++ Enum.flat_map(caps, &Map.get(@params_by_cap, &1, []))
    Enum.uniq(base)
  end

  # 0 healthy, -1 degraded or throttled, -2 half-open (probing), -3 open
  defp status_code(key) do
    case {Health.state(key), Health.factor(key)} do
      {:open, _} -> -3
      {:half_open, _} -> -2
      {_, f} when f < 1.0 -> -1
      _ -> 0
    end
  end

  defp health(key) do
    %{
      "state" => Atom.to_string(Health.state(key)),
      "factor" => Health.factor(key),
      "ttft_ms_ewma" => Health.ttft_ms(key),
      "incidents" => incidents(key)
    }
  end

  defp incidents(key) do
    for i <- Health.incidents(key) do
      %{
        "kind" => i.kind,
        "started_at" =>
          i.started_at_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
        "duration_ms" => i.duration_ms
      }
    end
  end

  @doc """
  OpenRouter's generation stats of request row `row` (`Ket.AI.Observe.Read.get/3`) in env `env_id`; Ket's own
  fields under `ket`. Costs are USD; the cache discount is priced at the target's current catalog prices.
  """
  @spec generation(String.t(), map()) :: map()
  def generation(env_id, row) do
    u = row.usage
    prompt = u.input + u.cache_read + u.cache_write_5m + u.cache_write_1h

    provider =
      Enum.find_value(Snapshot.get(env_id).providers, fn {_, p} ->
        if p.id == row.provider_id, do: p
      end)

    prices = provider && Cost.prices(provider, row.upstream_model)
    # the discount depends on cache reads only, not on the format
    discount = Cost.breakdown(u, prices, nil).cache_discount
    provider_cost = row.upstream_cost_micros || row[:provider_cost_micros] || row.cost_micros

    %{
      "data" => %{
        "id" => row.id,
        "total_cost" => usd(row.cost_micros),
        "cache_discount" => usd(discount),
        "upstream_inference_cost" => usd(provider_cost),
        "created_at" => DateTime.to_iso8601(row.ts),
        "model" => row.requested_model,
        "app_id" => nil,
        "streamed" => row.stream,
        "cancelled" => row.status == "client_aborted",
        "provider_name" => row.provider_slug,
        "latency" => row.latency_ms,
        "moderation_latency" => nil,
        "generation_time" => max(row.latency_ms - div(row.ket_overhead_us, 1000), 0),
        "finish_reason" => row.finish_reason,
        "native_finish_reason" => row.finish_reason,
        "tokens_prompt" => prompt,
        "tokens_completion" => u.output,
        "native_tokens_prompt" => prompt,
        "native_tokens_completion" => u.output,
        "native_tokens_reasoning" => u.reasoning,
        "native_tokens_cached" => u.cache_read,
        "num_media_prompt" => nil,
        "num_media_completion" => nil,
        "num_search_results" => nil,
        "origin" => row[:app] || "",
        "usage" => usd(row.cost_micros),
        # every provider key in Ket is the owner's own
        "is_byok" => true,
        "ket" => %{
          "status" => row.status,
          "http_status" => row.http_status,
          "error_code" => row.error_code,
          "attempts" => row.attempts,
          "provider_id" => row.provider_id,
          "upstream_model" => row.upstream_model,
          "route_reason" => row.route_reason,
          "app" => row[:app],
          "insured" => row[:insured] == true,
          "cost_micros" => row.cost_micros,
          "provider_cost_micros" => provider_cost,
          "cache_discount_micros" => discount,
          "usage_estimated" => row.usage_estimated,
          "ttft_ms" => row.ttft_ms,
          "cache_write_tokens" => u.cache_write_5m + u.cache_write_1h
        }
      }
    }
  end

  @doc """
  ClickHouse options for the reads: `opts[:conn]`, else `config :ket, Ket.AI.Endpoints, conn:` (tests), else the
  default read pool.
  """
  @spec ch_opts(keyword()) :: keyword()
  def ch_opts(opts) do
    case opts[:conn] || Keyword.get(Application.get_env(:ket, __MODULE__, []), :conn) do
      nil -> []
      conn -> [conn: conn]
    end
  end

  @doc "Micro-USD as USD (a float)."
  @spec usd(integer() | nil) :: float()
  def usd(nil), do: 0.0
  def usd(micros), do: micros / 1_000_000

  @doc """
  Provider and target health of `env_id` (Op `ai_status.get`): every effective provider with its targets (those
  with health history on this node, alias targets and direct models), each with its breaker state, uptime over
  30 minutes and 30 days and its recent incidents; `status` is `operational`, `degraded` or `down` per provider
  and overall. Opts: `now_ms`, `conn`.
  """
  @spec status(String.t(), keyword()) :: map()
  def status(env_id, opts \\ []) do
    snap = Snapshot.get(env_id)
    now = opts[:now_ms] || System.os_time(:millisecond)

    pairs = status_pairs(env_id, snap)
    stats = read_stats(env_id, pairs, now, opts)

    providers =
      for {_, p} <- Enum.sort_by(snap.providers, &elem(&1, 0)) do
        targets =
          for {pid, m} <- Enum.sort(pairs), pid == p.id do
            target_status({env_id, pid, m}, Map.get(stats, {pid, m}, %{}))
          end

        %{
          provider_id: p.id,
          slug: p.slug,
          api_type: Atom.to_string(p.api_type),
          usable: p.usable,
          unusable_reason: p.unusable_reason,
          status: provider_status(p, targets),
          targets: targets
        }
      end

    %{status: overall(providers), providers: providers}
  end

  # the pairs with health history on this node, alias targets and direct models, of existing providers
  defp status_pairs(env_id, snap) do
    by_id = Map.new(snap.providers, fn {_, p} -> {p.id, p} end)

    (for(r <- Health.list(env_id), do: {r.provider_id, r.upstream_model}) ++
       for(
         {_, %{mapping: %{targets: ts}}} <- Map.get(snap, :aliases, %{}),
         t <- ts,
         do: {t["provider_id"], t["upstream_model"]}
       ) ++ for({pair, _} <- snap.direct, do: pair))
    |> Enum.uniq()
    |> Enum.filter(fn {pid, m} -> is_binary(m) and Map.has_key?(by_id, pid) end)
  end

  defp target_status({_env_id, _pid, m} = key, s) do
    %{
      upstream_model: m,
      state: Atom.to_string(Health.state(key)),
      status: status_code(key),
      factor: Health.factor(key),
      uptime_last_30m: get_in(s, ["30m", :uptime]),
      uptime_last_30d: get_in(s, ["30d", :uptime]),
      requests_last_30d: get_in(s, ["30d", :requests]) || 0,
      incidents: incidents(key)
    }
  end

  defp provider_status(%{usable: false}, _), do: "down"
  defp provider_status(_, []), do: "operational"

  defp provider_status(_, targets) do
    cond do
      Enum.all?(targets, &(&1.state == "open")) -> "down"
      Enum.any?(targets, &(&1.status != 0)) -> "degraded"
      true -> "operational"
    end
  end

  defp overall(providers) do
    st = Enum.map(providers, & &1.status)

    cond do
      st == [] -> "operational"
      Enum.all?(st, &(&1 == "down")) -> "down"
      Enum.any?(st, &(&1 != "operational")) -> "degraded"
      true -> "operational"
    end
  end
end

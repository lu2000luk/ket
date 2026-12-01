defmodule Ket.AI.Catalog.ModelsDev do
  @moduledoc """
  The models.dev catalog (`https://models.dev/api.json`, 04 §6.1 import): every provider it knows with its models,
  fetched through `Ket.Egress` (`config :ket, Ket.AI, models_dev_url:`) and kept for an hour on this node; a failed
  refresh serves the previous copy. Refused like the sync while `KET_AI_CATALOG_SYNC=false`.

  Each model normalizes into catalog data:

    * `cost.input` / `output` / `cache_read` / `cache_write` (USD per million tokens) → `price_input`,
      `price_output`, `price_cache_read`, `price_cache_write_5m` in micro-USD per million; tiered prices are left
      out (the base tier is kept);
    * `kind` from `type` (`embedding`, `reranking` → rerank, `image`, `video`, `speech` → tts,
      `transcription` → stt), else from `modalities.output` (text → chat, image, video, audio → tts);
    * `limit.context` / `limit.output` → `context_window` / `max_output`;
    * capabilities from `tool_call` (tools), `reasoning`, `structured_output` (json_schema), `temperature`
      (sampling_params) and `modalities.input` (image → vision, pdf, audio, video);
    * `reasoning_options` `{type: "effort", values}` → `effort_levels` (the known levels, lowest first; a toggle or
      budget option leaves it out, so the param matrix decides);
    * `release_date`, `name`; `cache_mode` explicit_markers with a cache-write price, implicit with only a read one.
  """
  alias Ket.AI.Catalog
  alias Ket.Error

  @url "https://models.dev/api.json"
  @key {__MODULE__, :doc}
  @ttl_ms 3_600_000

  @doc """
  The providers: `{:ok, [%{id, name, api, doc, models}]}` sorted by id (`models` is the count), filtered by `q`
  (substring of the id or name, case-insensitive).
  """
  @spec providers(String.t() | nil) :: {:ok, [map()]} | {:error, Error.t()}
  def providers(q \\ nil) do
    q = q && String.downcase(q)

    with {:ok, doc} <- doc() do
      {:ok,
       for {_, p} <- doc,
           q in [nil, ""] or String.contains?(String.downcase(p.id <> " " <> p.name), q) do
         p |> Map.delete(:models) |> Map.put(:models, map_size(p.models))
       end
       |> Enum.sort_by(& &1.id)}
    end
  end

  @doc "One provider with its models: `{:ok, %{id, name, api, doc, models: %{model_id => data}}}`."
  @spec provider(String.t()) :: {:ok, map()} | {:error, Error.t()}
  def provider(id) do
    with {:ok, doc} <- doc() do
      case Map.fetch(doc, id) do
        {:ok, p} -> {:ok, p}
        :error -> {:error, Error.new(:not_found, "models.dev lists no provider #{inspect(id)}")}
      end
    end
  end

  @doc "Drops this node's cached copy (the next call fetches)."
  def invalidate, do: :persistent_term.erase(@key)

  defp doc do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@key, nil) do
      {at, doc} when now - at < @ttl_ms -> {:ok, doc}
      stale -> refresh(now, stale)
    end
  end

  defp refresh(now, stale) do
    case fetch() do
      {:ok, doc} ->
        :persistent_term.put(@key, {now, doc})
        {:ok, doc}

      # sync off is a policy, not an outage: never serve the old copy past it
      # an outage: the stale copy counts as fresh for another minute, so callers do not each wait on a retry
      {:error, %Error{code: :upstream_error}} when stale != nil ->
        :persistent_term.put(@key, {now - @ttl_ms + 60_000, elem(stale, 1)})
        {:ok, elem(stale, 1)}

      error ->
        error
    end
  end

  defp fetch do
    cfg = Application.get_env(:ket, Ket.AI, [])

    if Catalog.sync_enabled?() do
      result =
        Ket.Egress.request(
          "GET",
          cfg[:models_dev_url] || @url,
          [{"accept", "application/json"}],
          "",
          timeout: 60_000,
          max_body: 64 * 1024 * 1024,
          allow_private: true,
          allow_hosts: Keyword.get(cfg, :allow_hosts, [])
        )

      decode(result)
    else
      {:error,
       Error.new(
         :invalid_input,
         "catalog sync is off on this install (KET_AI_CATALOG_SYNC=false)"
       )}
    end
  end

  defp decode(result) do
    with {:ok, %{status: 200, body: body}} <- result,
         {:ok, doc} <- Jason.decode(body),
         {:ok, parsed} when map_size(parsed) > 0 <- parse(doc) do
      {:ok, parsed}
    else
      {:ok, %{status: s}} -> upstream("models.dev answered #{s}")
      {:ok, %{}} -> upstream("models.dev listed no providers")
      {:error, %Jason.DecodeError{}} -> upstream("models.dev sent invalid JSON")
      {:error, :bad_shape} -> upstream("models.dev sent no provider map")
      {:error, reason} -> upstream("models.dev is unreachable (#{inspect(reason)})")
    end
  end

  defp upstream(msg), do: {:error, Error.new(:upstream_error, msg)}

  @doc "Normalizes an `api.json` body: `{:ok, %{id => provider}}` or `{:error, :bad_shape}`."
  @spec parse(term()) :: {:ok, map()} | {:error, :bad_shape}
  def parse(doc) when is_map(doc) do
    {:ok,
     for {id, %{"models" => models} = p} <- doc,
         id?(id),
         is_map(models),
         into: %{} do
       {id,
        %{
          id: id,
          name: text(p["name"]) || id,
          api: text(p["api"]),
          doc: text(p["doc"]),
          models: for({mid, m} <- models, id?(mid), is_map(m), into: %{}, do: {mid, model(m)})
        }}
     end}
  end

  def parse(_), do: {:error, :bad_shape}

  defp id?(id), do: is_binary(id) and Catalog.valid_model(id) == :ok

  @doc false
  def model(m) do
    cost = map(m["cost"])
    limit = map(m["limit"])
    mods = map(m["modalities"])
    ins = strings(mods["input"])
    outs = strings(mods["output"])

    %{
      "kind" => kind(m["type"], outs),
      "name" => text(m["name"]),
      "context_window" => int(limit["context"]),
      "max_output" => int(limit["output"]),
      "price_input" => usd(cost["input"]),
      "price_output" => usd(cost["output"]),
      "price_cache_read" => usd(cost["cache_read"]),
      "price_cache_write_5m" => usd(cost["cache_write"]),
      "cache_mode" => cache_mode(cost),
      "capabilities" => caps(m, ins),
      "effort_levels" => efforts(m["reasoning_options"]),
      "release_date" => date(m["release_date"])
    }
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  @types %{
    "embedding" => "embedding",
    "reranking" => "rerank",
    "image" => "image",
    "video" => "video",
    "speech" => "tts",
    "transcription" => "stt"
  }

  defp kind(type, outs) do
    cond do
      Map.has_key?(@types, type) -> @types[type]
      "text" in outs or outs == [] -> "chat"
      "image" in outs -> "image"
      "video" in outs -> "video"
      "audio" in outs -> "tts"
      true -> "chat"
    end
  end

  @flags [
    {"tool_call", "tools"},
    {"reasoning", "reasoning"},
    {"structured_output", "json_schema"},
    {"temperature", "sampling_params"}
  ]
  @modal_caps [{"image", "vision"}, {"pdf", "pdf"}, {"audio", "audio"}, {"video", "video"}]

  defp caps(m, ins) do
    (for({f, c} <- @flags, m[f] == true, do: c) ++ for({i, c} <- @modal_caps, i in ins, do: c))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @efforts ~w(none minimal low medium high xhigh max)

  defp efforts(opts) when is_list(opts) do
    values =
      Enum.find_value(opts, [], fn
        %{"type" => "effort", "values" => v} when is_list(v) -> v
        _ -> nil
      end)

    case Enum.filter(@efforts, &(&1 in values)) do
      [] -> nil
      l -> l
    end
  end

  defp efforts(_), do: nil

  defp cache_mode(cost) do
    cond do
      is_integer(usd(cost["cache_write"])) -> "explicit_markers"
      is_integer(usd(cost["cache_read"])) -> "implicit"
      true -> "none"
    end
  end

  # USD per million tokens → integer micro-USD per million; nil when absent, negative or absurd
  defp usd(v) when is_number(v) and v >= 0 and v < 1.0e9, do: round(v * 1_000_000)
  defp usd(_), do: nil

  defp int(v) when is_integer(v) and v > 0, do: v
  defp int(_), do: nil

  defp date(v) when is_binary(v) do
    if String.match?(v, ~r/\A\d{4}(-\d{2}){0,2}\z/), do: v
  end

  defp date(_), do: nil

  # 200 bytes (the catalog's string limit), cut on a character boundary
  defp text(v) when is_binary(v) and v != "" do
    if byte_size(v) <= 200,
      do: v,
      else: v |> binary_part(0, 200) |> String.chunk(:valid) |> hd()
  end

  defp text(_), do: nil

  defp map(v) when is_map(v), do: v
  defp map(_), do: %{}

  defp strings(v) when is_list(v), do: Enum.filter(v, &is_binary/1)
  defp strings(_), do: []
end

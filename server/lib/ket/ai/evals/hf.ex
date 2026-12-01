defmodule Ket.AI.Evals.HF do
  @moduledoc """
  The Hugging Face dataset viewer API (`https://datasets-server.huggingface.co`, 04 §15.3 as built, owner item 3g):
  `splits/2` (`/splits`), `rows/6` (`/rows`, at most 100 rows a page, with `num_rows_total`), `parquet/4`
  (`/parquet`: the auto-converted parquet files and their `huggingface.co/.../resolve/...` URLs) and `public?/1`
  (the Hub's `/api/datasets/<id>` answered without a token says neither `private` nor `gated`). Everything goes
  through `Ket.Egress`; a token (from a project secret) is sent as `Authorization: Bearer` to these two hosts only.

  `config :ket, #{inspect(__MODULE__)}, viewer_url:, hub_url:, allow_hosts:, retry_ms:` points it at a fake in
  tests. A 429 is retried twice after `retry_ms` (default 2 s, doubled), then `rate_limited`.
  """
  alias Ket.Error

  @viewer "https://datasets-server.huggingface.co"
  @hub "https://huggingface.co"
  @page 100
  # owner/name, or a bare legacy name (squad, imdb)
  @id ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,95}(\/[A-Za-z0-9][A-Za-z0-9._-]{0,95})?\z/
  @name ~r/\A[^\x00-\x1f]{1,200}\z/u

  @doc "Rows per `/rows` page (the API's maximum)."
  def page_size, do: @page

  @doc "Whether `id` is a Hugging Face dataset id (`owner/name` or a legacy bare name)."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id), do: is_binary(id) and id =~ @id

  @doc "Whether `name` is a usable config or split name."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and name =~ @name

  @doc "`[%{config, split}]` of a dataset."
  @spec splits(String.t(), String.t() | nil) :: {:ok, [map()]} | {:error, Error.t()}
  def splits(id, token) do
    case get(:viewer, "/splits", [dataset: id], token, id) do
      {:ok, %{"splits" => splits}} when is_list(splits) ->
        {:ok,
         for(
           %{"config" => c, "split" => s} <- splits,
           is_binary(c) and is_binary(s),
           do: %{config: c, split: s}
         )}

      {:ok, _} ->
        upstream("Hugging Face listed no splits for #{id}")

      e ->
        e
    end
  end

  @doc """
  One page of rows: `%{features: [%{name, type}], rows: [%{idx, row}], total: integer | nil}` (`length` ≤ 100).
  """
  @spec rows(
          String.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          pos_integer(),
          String.t() | nil
        ) ::
          {:ok, map()} | {:error, Error.t()}
  def rows(id, config, split, offset, length, token) do
    q = [dataset: id, config: config, split: split, offset: offset, length: min(length, @page)]

    case get(:viewer, "/rows", q, token, id) do
      {:ok, %{"rows" => rows} = body} when is_list(rows) ->
        {:ok,
         %{
           features: features(body["features"]),
           rows: for(%{"row_idx" => i, "row" => %{} = r} <- rows, do: %{idx: i, row: r}),
           total: if(is_integer(body["num_rows_total"]), do: body["num_rows_total"])
         }}

      {:ok, _} ->
        upstream("Hugging Face sent no rows")

      e ->
        e
    end
  end

  defp features(fs) when is_list(fs),
    do: for(%{"name" => n} = f <- fs, is_binary(n), do: %{name: n, type: type(f["type"])})

  defp features(_), do: []

  # a feature type as one word: string, int64, list, Sequence, ...
  defp type(%{"dtype" => d}) when is_binary(d), do: d
  defp type(%{"_type" => t}) when is_binary(t), do: t
  defp type(l) when is_list(l), do: "list"
  defp type(_), do: "unknown"

  @doc "The parquet files (`%{url, size}`) of one config and split; public datasets need no token."
  @spec parquet(String.t(), String.t(), String.t(), String.t() | nil) ::
          {:ok, [map()]} | {:error, Error.t()}
  def parquet(id, config, split, token) do
    case get(:viewer, "/parquet", [dataset: id, config: config, split: split], token, id) do
      {:ok, %{"parquet_files" => files}} when is_list(files) ->
        {:ok,
         for(
           %{"url" => u} = f <- files,
           is_binary(u),
           f["config"] in [nil, config] and f["split"] in [nil, split],
           do: %{url: u, size: f["size"]}
         )}

      {:ok, _} ->
        upstream("Hugging Face listed no parquet files")

      e ->
        e
    end
  end

  @doc "Whether anyone may read the dataset without a token (not private, not gated)."
  @spec public?(String.t()) :: boolean()
  def public?(id) do
    case get(:hub, "/api/datasets/" <> id, [], nil, id) do
      {:ok, %{} = m} -> m["private"] != true and m["gated"] in [nil, false]
      _ -> false
    end
  end

  # --- HTTP -------------------------------------------------------------------------------------------------------

  defp get(base, path, query, token, id, attempt \\ 0) do
    cfg = Application.get_env(:ket, __MODULE__, [])
    root = if base == :viewer, do: cfg[:viewer_url] || @viewer, else: cfg[:hub_url] || @hub
    url = root <> path <> if(query == [], do: "", else: "?" <> URI.encode_query(query))

    auth =
      if is_binary(token) and token != "", do: [{"authorization", "Bearer " <> token}], else: []

    res =
      Ket.Egress.request("GET", url, [{"accept", "application/json"} | auth], "",
        timeout: 30_000,
        max_body: 16 * 1024 * 1024,
        overflow: :error,
        allow_hosts: Keyword.get(cfg, :allow_hosts, [])
      )

    case res do
      {:ok, %{status: 429}} when attempt < 2 ->
        Process.sleep(Keyword.get(cfg, :retry_ms, 2_000) * (attempt + 1))
        get(base, path, query, token, id, attempt + 1)

      other ->
        decode(other, id)
    end
  end

  defp decode({:ok, %{status: 200, body: body}}, _id) do
    case Jason.decode(body) do
      {:ok, j} -> {:ok, j}
      _ -> upstream("Hugging Face sent invalid JSON")
    end
  end

  defp decode({:ok, %{status: s}}, id) when s in [401, 403, 404] do
    {:error,
     Error.new(
       :not_found,
       "Hugging Face has no dataset #{id} with that config and split, or it needs a token (private or gated)",
       %{reason: "hf_not_found", status: s}
     )}
  end

  defp decode({:ok, %{status: 429}}, _id),
    do:
      {:error,
       Error.new(:rate_limited, "Hugging Face is rate limiting; add a token or retry later")}

  defp decode({:ok, %{status: s, body: body}}, _id),
    do: upstream("Hugging Face answered #{s}#{message(body)}")

  defp decode({:error, :too_large}, _id), do: upstream("Hugging Face sent more than 16 MB")

  defp decode({:error, reason}, _id),
    do: upstream("Hugging Face is unreachable (#{inspect(reason)})")

  # the viewer's {"error": "..."} body, cut short (it never holds the token)
  defp message(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => e}} when is_binary(e) -> ": " <> String.slice(e, 0, 200)
      _ -> ""
    end
  end

  defp upstream(msg), do: {:error, Error.new(:upstream_error, msg)}
end

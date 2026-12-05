defmodule Ket.Proxy.Ranges do
  @moduledoc """
  The published IP ranges of the `cloudflare`, `fastly` and `cloudfront` presets (12 §3.2).

  Every node holds one `:persistent_term` copy (`data/0`): the bundled snapshot (`priv/proxy/ranges.json`, used by
  air-gapped installs with `KET_PROXY_RANGES_AUTO_UPDATE=false`) until a refresh succeeds. `refresh/1` (the daily
  `Ket.Proxy.Jobs.RefreshRanges`, or Op `proxy_settings.refresh_ranges`) fetches each list through `Ket.Egress`,
  keeps the last good list of a provider that fails, stores the result in the app DB (`instance_settings` row
  `proxy_ranges`, read by `load/0` at boot) and puts it on every node.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Proxy.CIDR

  @row "proxy_ranges"
  @key {__MODULE__, :data}
  @sources [
    {"cloudflare", "https://api.cloudflare.com/client/v4/ips"},
    {"fastly", "https://api.fastly.com/public-ip-list"},
    {"cloudfront", "https://ip-ranges.amazonaws.com/ip-ranges.json"}
  ]
  # ip-ranges.json is ~3 MB
  @max_body 16 * 1024 * 1024

  @typedoc "`lists`: provider => CIDRs; `status`: provider => source/fetched_at/count/error; `version` a cache key."
  @type t :: %{
          version: integer(),
          lists: %{String.t() => [String.t()]},
          status: %{String.t() => map()}
        }

  @doc "The providers with fetched ranges and their URLs."
  @spec sources() :: [{String.t(), String.t()}]
  def sources, do: @sources

  @doc "This node's ranges (the bundled snapshot until a refresh or `load/0` put others)."
  @spec data() :: t()
  def data do
    case :persistent_term.get(@key, nil) do
      nil ->
        d = bundled()
        :persistent_term.put(@key, d)
        d

      d ->
        d
    end
  end

  @doc "The CIDR list of `provider` (empty when unknown)."
  @spec list(String.t()) :: [String.t()]
  def list(provider), do: Map.get(data().lists, provider, [])

  @doc false
  # puts `d` on this node (the multicast target of refresh/1)
  def put(d) do
    :persistent_term.put(@key, d)
    :ok
  end

  @doc "The bundled snapshot."
  @spec bundled() :: t()
  # sobelow_skip ["Traversal.FileModule"]
  def bundled do
    raw = :ket |> Application.app_dir("priv/proxy/ranges.json") |> File.read!() |> Jason.decode!()

    lists = Map.new(@sources, fn {p, _} -> {p, raw[p] || []} end)

    %{
      version: 0,
      lists: lists,
      status:
        Map.new(lists, fn {p, l} ->
          {p, %{source: "bundled", fetched_at: raw["fetched_at"], count: length(l), error: nil}}
        end)
    }
  end

  @doc false
  # boot start function: the stored lists when auto-update is on (else the bundled snapshot stays); :ignore
  def load do
    if auto_update?() do
      case Ket.Repo.one(stored_query()) do
        nil -> :ok
        json -> json |> decode() |> put()
      end
    end

    :ignore
  rescue
    e ->
      Logger.warning("proxy ranges not loaded: #{Exception.message(e)}")
      :ignore
  end

  @doc "Whether `KET_PROXY_RANGES_AUTO_UPDATE` (default true) allows fetching."
  @spec auto_update?() :: boolean()
  def auto_update?, do: Application.get_env(:ket, :boot, [])[:proxy_ranges_auto_update] != false

  @doc """
  Fetches every provider's list (`fetch.(provider, url)` returns `{:ok, body}` or `{:error, reason}`; tests pass a
  fake), keeps the last good list of a provider that fails, then stores and applies the result on every node.
  `{:error, reasons}` when every provider failed (nothing changes then).
  """
  @spec refresh((String.t(), String.t() -> {:ok, binary()} | {:error, term()})) ::
          {:ok, t()} | {:error, %{String.t() => String.t()}}
  def refresh(fetch \\ &fetch/2), do: fetch |> fetch_all() |> commit()

  @doc "The fetch half of `refresh/1` (no DB access, so an Op runs it outside its transaction)."
  @spec fetch_all((String.t(), String.t() -> {:ok, binary()} | {:error, term()})) :: %{
          String.t() => term()
        }
  def fetch_all(fetch \\ &fetch/2) do
    Map.new(@sources, fn {p, url} ->
      {p, with({:ok, body} <- fetch.(p, url), do: parse(p, body))}
    end)
  end

  @doc "The store half of `refresh/1`: merges `fetch_all/1` results, stores them and puts them on every node."
  @spec commit(%{String.t() => term()}) :: {:ok, t()} | {:error, %{String.t() => String.t()}}
  def commit(results) do
    failed = for {p, {:error, r}} <- results, into: %{}, do: {p, reason(r)}

    if map_size(failed) == length(@sources) do
      {:error, failed}
    else
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      next = merge(data(), results, now)
      store(next)
      put(next)
      Ket.Repo.after_commit(fn -> :erpc.multicast(Node.list(), __MODULE__, :put, [next]) end)
      {:ok, next}
    end
  end

  defp merge(current, results, now) do
    Enum.reduce(results, %{current | version: System.system_time(:microsecond)}, fn
      {p, {:ok, cidrs}}, acc ->
        acc
        |> put_in([:lists, p], cidrs)
        |> put_in([:status, p], %{
          source: "fetched",
          fetched_at: now,
          count: length(cidrs),
          error: nil
        })

      {p, {:error, r}}, acc ->
        update_in(acc, [:status, p], &Map.merge(&1 || %{}, %{error: reason(r), failed_at: now}))
    end)
  end

  @doc "Parses a provider's response body into its CIDRs (every entry must parse, at least one)."
  @spec parse(String.t(), binary()) :: {:ok, [String.t()]} | {:error, term()}
  def parse(provider, body) do
    with {:ok, json} <- Jason.decode(body),
         cidrs when is_list(cidrs) and cidrs != [] <- extract(provider, json),
         true <- Enum.all?(cidrs, &(is_binary(&1) and CIDR.valid?(&1))) || {:error, :invalid_cidr},
         true <- not Enum.any?(cidrs, &too_broad?/1) || {:error, :range_too_broad} do
      {:ok, Enum.uniq(cidrs)}
    else
      {:error, %Jason.DecodeError{}} -> {:error, :invalid_json}
      {:error, _} = e -> e
      _ -> {:error, :no_ranges}
    end
  end

  # a tampered or buggy answer with 0.0.0.0/0 would trust every peer; no CDN publishes a block this wide
  defp too_broad?(cidr) do
    case CIDR.parse(cidr) do
      {:ok, {4, _, len}} -> len < 8
      {:ok, {6, _, len}} -> len < 24
    end
  end

  defp extract("cloudflare", %{"result" => %{} = r}),
    do: List.wrap(r["ipv4_cidrs"]) ++ List.wrap(r["ipv6_cidrs"])

  defp extract("fastly", %{} = r), do: List.wrap(r["addresses"]) ++ List.wrap(r["ipv6_addresses"])

  # only the ranges CloudFront uses to reach origins
  defp extract("cloudfront", %{} = r) do
    for(
      %{"service" => "CLOUDFRONT_ORIGIN_FACING", "ip_prefix" => p} <- List.wrap(r["prefixes"]),
      do: p
    ) ++
      for %{"service" => "CLOUDFRONT_ORIGIN_FACING", "ipv6_prefix" => p} <-
            List.wrap(r["ipv6_prefixes"]),
          do: p
  end

  defp extract(_provider, _json), do: nil

  defp fetch(_provider, url) do
    case Ket.Egress.request("GET", url, [{"accept", "application/json"}], "",
           timeout: 30_000,
           max_body: @max_body,
           overflow: :error
         ) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: status}} -> {:error, {:http_status, status}}
      {:error, _} = e -> e
    end
  end

  defp reason({:http_status, s}), do: "HTTP #{s}"
  defp reason(r) when is_atom(r), do: Atom.to_string(r)
  defp reason(r), do: inspect(r)

  defp store(d) do
    Ket.Repo.insert_all("instance_settings", [%{key: @row, value: Jason.encode!(encode(d))}],
      on_conflict: {:replace, [:value]},
      conflict_target: :key
    )
  end

  defp stored_query, do: from(s in "instance_settings", where: s.key == ^@row, select: s.value)

  defp encode(d), do: %{"version" => d.version, "lists" => d.lists, "status" => d.status}

  defp decode(json) do
    raw = Jason.decode!(json)
    base = bundled()

    %{
      version: raw["version"] || 0,
      lists: Map.merge(base.lists, Map.take(raw["lists"] || %{}, Map.keys(base.lists))),
      status:
        Map.merge(
          base.status,
          Map.new(Map.take(raw["status"] || %{}, Map.keys(base.lists)), fn {p, s} ->
            {p, Map.new(s, fn {k, v} -> {String.to_existing_atom(k), v} end)}
          end)
        )
    }
  end
end

defmodule Ket.Ingest.UA do
  @moduledoc """
  User-agent parsing for enrichment (02 §3.3, §3.5): `ua_inspector` over the Matomo device-detector regexes in
  `priv/ua_inspector`, behind an ETS cache.

  The cache is keyed by `:erlang.phash2/1` of the normalized UA and stores the full string, so a hash collision is a
  miss, never a wrong answer. Entries live 1 h; the table holds at most 50,000 entries. This process (the edge
  role's "UA cache owner", 02 §6.1) only owns the table; callers read and write it directly.

  Hostile input: the UA is cut to 512 bytes before parsing (the regexes then run on bounded input, and every
  real browser UA fits) and invalid UTF-8 is replaced, so results are valid strings. Without the cache (the owner is
  not running) every call parses inline.

  `device_type` is a `device_type` registry key (01 §4.8): `desktop`, `mobile` (smartphone, phablet, feature phone),
  `tablet`, `bot`; other device-detector types are lowercased with `_` for separators (e.g. `tv`, `smart_display`),
  which enrichment keeps with an `unknown_registry_value` warning unless the project registered them.
  """
  use GenServer

  @table :ket_ua_cache
  @max_entries 50_000
  @ttl_ms 3_600_000
  @max_bytes 512

  @empty %{browser: nil, browser_version: nil, os: nil, os_version: nil, device_type: nil}

  @type result :: %{
          browser: String.t() | nil,
          browser_version: String.t() | nil,
          os: String.t() | nil,
          os_version: String.t() | nil,
          device_type: String.t() | nil
        }

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl GenServer
  def init(nil) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, nil}
  end

  @doc false
  # `ua_inspector` `init:` hook (config.exs): the bundled regexes, resolved at runtime so releases find them
  def configure,
    do:
      Application.put_env(
        :ua_inspector,
        :database_path,
        Application.app_dir(:ket, "priv/ua_inspector")
      )

  @doc "Cache capacity (entries)."
  def max_entries, do: @max_entries

  @doc "Parses `ua` (cached). Never raises; unknown parts are nil."
  @spec parse(String.t() | nil) :: result()
  def parse(ua) when is_binary(ua) and ua != "" do
    ua = ua |> binary_part(0, min(byte_size(ua), @max_bytes)) |> String.replace_invalid()
    key = :erlang.phash2(ua)
    now = System.monotonic_time(:millisecond)

    case cached(key) do
      [{_, ^ua, result, at}] when now - at < @ttl_ms ->
        result

      _ ->
        result = parse_uncached(ua)
        store(key, ua, result, now)
        result
    end
  end

  def parse(_ua), do: @empty

  defp cached(key) do
    :ets.lookup(@table, key)
  rescue
    ArgumentError -> []
  end

  # shortcut: a full table is emptied, not LRU-evicted; a UA-diverse flood then costs honest UAs one miss each
  defp store(key, ua, result, now) do
    if :ets.info(@table, :size) >= @max_entries, do: :ets.delete_all_objects(@table)
    :ets.insert(@table, {key, ua, result, now})
  rescue
    ArgumentError -> true
  end

  defp parse_uncached(ua) do
    ua |> UAInspector.parse() |> to_result()
  rescue
    _ -> @empty
  end

  defp to_result(%UAInspector.Result.Bot{}), do: %{@empty | device_type: "bot"}

  defp to_result(%UAInspector.Result{client: client, os: os, device: device}) do
    {browser, browser_version} =
      case client do
        %UAInspector.Result.Client{name: n, version: v} -> {str(n), str(v)}
        _ -> {nil, nil}
      end

    {os_name, os_version} =
      case os do
        %UAInspector.Result.OS{name: n, version: v} -> {str(n), str(v)}
        _ -> {nil, nil}
      end

    type =
      case device do
        %UAInspector.Result.Device{type: t} -> device_type(str(t))
        _ -> nil
      end

    %{
      browser: browser,
      browser_version: browser_version,
      os: os_name,
      os_version: os_version,
      device_type: type
    }
  end

  defp to_result(_other), do: @empty

  defp device_type(nil), do: nil
  defp device_type(t) when t in ["smartphone", "phablet", "feature phone"], do: "mobile"

  defp device_type(t),
    do: t |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_") |> String.trim("_")

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_v), do: nil
end

defmodule Ket.Query.Platforms do
  @moduledoc """
  A user's platforms (02 §9.7, owner item 3j): the `os` list of users.get / users.list and the user filter
  properties `$os_name` / `$os_type` ("uses android", "has desktop"), from the `user_platforms` rollup (one row
  per user, raw OS and SDK `lib`). One rule table normalizes both in Elixir (`entries/1`) and in ClickHouse
  (`filter_sql/3`), so names agree. A filter matches any raw `(os, lib)` row, while the profile shows one entry per
  name with the latest row's type and client: a user on macOS through a browser and a Node server SDK is one `macos`
  entry, yet both `$os_type eq desktop` and `eq server` match.

  Names: `android`, `ios` (iOS and iPadOS), `win32`, `macos`, `linux` (and distributions), `chromeos`,
  `windows_phone`; any other OS lower-cased with `_` separators; `server` for a server SDK event without an OS,
  `unknown` for an SDK event without one. Types: `mobile` (phones and tablets), `desktop`, `server`, `other`.
  """
  alias Ket.Query.Params

  # {lower-cased OS prefix, name}, first match wins
  @names [
    {"windows phone", "windows_phone"},
    {"windows", "win32"},
    {"win32", "win32"},
    {"ipados", "ios"},
    {"ios", "ios"},
    {"iphone", "ios"},
    {"mac", "macos"},
    {"os x", "macos"},
    {"darwin", "macos"},
    {"android", "android"},
    {"chrom", "chromeos"},
    {"linux", "linux"},
    {"gnu/linux", "linux"},
    {"ubuntu", "linux"},
    {"debian", "linux"},
    {"fedora", "linux"},
    {"centos", "linux"},
    {"red hat", "linux"},
    {"opensuse", "linux"},
    {"arch linux", "linux"},
    {"mint", "linux"}
  ]
  @mobile ~w(android ios windows_phone)
  @desktop ~w(win32 macos linux chromeos)
  # `$lib` of server SDKs (Ket's and the PostHog-compatible ones; keep in step with `Ket.Ingest.Compat`)
  @server_libs ~w(ket-node ket-edge ket-go ket-jvm ket-elixir ket-python ket-dotnet ket-ruby ket-php ket-rust
                  posthog-node posthog-python posthog-go posthog-ruby posthog-php posthog-java posthog-dotnet
                  posthog-elixir posthog-rs)
  @browser_libs ~w(web ket-js)

  @props ~w($os_name $os_type)

  @doc "The virtual user properties this module answers."
  @spec props() :: [String.t()]
  def props, do: @props

  @doc "The normalized OS name of a raw `os` and `lib` (see the moduledoc)."
  @spec name(String.t() | nil, String.t() | nil) :: String.t()
  def name(os, lib) do
    case String.downcase(String.trim(os || ""), :ascii) do
      "" ->
        if server_lib?(lib), do: "server", else: "unknown"

      l ->
        known_name(l) || l |> String.replace(~r/[^a-z0-9]+/, "_") |> String.trim("_")
    end
  end

  defp known_name(l), do: Enum.find_value(@names, fn {p, n} -> String.starts_with?(l, p) && n end)

  @doc "The type of a platform: its device type wins, then a server SDK, then the OS name."
  @spec type(String.t(), String.t() | nil, String.t() | nil) :: String.t()
  def type(name, device_type, lib) do
    cond do
      device_type in ["mobile", "tablet"] -> "mobile"
      device_type == "desktop" -> "desktop"
      server_lib?(lib) -> "server"
      name in @mobile -> "mobile"
      name in @desktop -> "desktop"
      true -> "other"
    end
  end

  defp server_lib?(lib), do: lib in @server_libs

  @doc """
  The `os` list of one user from `user_platforms` rows (maps with `os`, `lib`, `first_seen`, `last_seen`,
  `event_count`, `os_version`, `device_type`, `device_model`, `browser`, `browser_version`, `lib_version`,
  `app_version`; nil for unknown): one entry per name, latest use first. The latest row of a name gives its
  version, type and `associated_client`.
  """
  @spec entries([map()]) :: [map()]
  def entries(rows) do
    rows
    |> Enum.group_by(&name(&1.os, &1.lib))
    |> Enum.map(fn {name, rs} ->
      latest = Enum.max_by(rs, & &1.last_seen, DateTime)

      %{
        name: name,
        type: type(name, latest.device_type, latest.lib),
        last_use: latest.last_seen,
        first_use: rs |> Enum.map(& &1.first_seen) |> Enum.min(DateTime),
        event_count: rs |> Enum.map(& &1.event_count) |> Enum.sum(),
        os_version: latest.os_version,
        associated_client: client(latest)
      }
    end)
    |> Enum.sort_by(& &1.last_use, {:desc, DateTime})
  end

  defp client(r) do
    kind =
      cond do
        r.browser != nil or r.lib in @browser_libs -> "browser"
        server_lib?(r.lib) -> "server"
        r.lib != nil -> "app"
        true -> "unknown"
      end

    %{
      kind: kind,
      lib: r.lib,
      lib_version: r.lib_version,
      browser: r.browser,
      browser_version: r.browser_version,
      app_version: r.app_version,
      device_model: r.device_model
    }
  end

  @doc """
  The `{u, sx}` subquery of a `$os_name` / `$os_type` user filter: one row per user and platform, `u` the canonical
  user, `sx` the platform's name or type (so `IN (... WHERE pred)` means "any platform matches").
  """
  @spec filter_sql(map(), Params.t(), String.t()) :: {String.t(), Params.t()}
  def filter_sql(ctx, params, prop) when prop in @props do
    {servers, params} = Params.bind(params, @server_libs, "Array(String)")
    name = name_sql(servers)
    sx = if prop == "$os_name", do: name, else: type_sql(name, servers)

    sql = """
    SELECT #{ctx.canon_fn}(user_id) AS u, #{sx} AS sx FROM (
      SELECT user_id, os, lib, argMaxMerge(device_type) AS dt
      FROM #{ctx.database}.user_platforms
      WHERE env_id = {env:UUID}
      GROUP BY user_id, os, lib
    )
    """

    {sql, params}
  end

  # the rule table as SQL over `os` / `lib`; literals are this module's constants
  defp name_sql(servers) do
    l = "lower(trimBoth(os))"
    rules = Enum.map_join(@names, ", ", fn {p, n} -> "startsWith(#{l}, '#{p}'), '#{n}'" end)

    "multiIf(#{l} = '', if(has(#{servers}, lib), 'server', 'unknown'), #{rules}, " <>
      "trim(BOTH '_' FROM replaceRegexpAll(#{l}, '[^a-z0-9]+', '_')))"
  end

  defp type_sql(name, servers) do
    list = &Enum.map_join(&1, ", ", fn n -> "'#{n}'" end)

    "multiIf(dt IN ('mobile', 'tablet'), 'mobile', dt = 'desktop', 'desktop', has(#{servers}, lib), 'server', " <>
      "#{name} IN (#{list.(@mobile)}), 'mobile', #{name} IN (#{list.(@desktop)}), 'desktop', 'other')"
  end
end

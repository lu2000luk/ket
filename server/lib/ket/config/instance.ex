defmodule Ket.Config.Instance do
  @moduledoc """
  Instance settings: the boot settings of `Ket.Config.instance_settings/0` an instance admin stores in the app DB
  (`instance_settings`, the raw text an env var would hold, parsed by the same `Ket.Config.parse_setting/2`).

  Precedence: a set `KET_*` env var, then the stored value, then the default. The effective value is what
  `config :ket, :boot` holds (and `config :ket, :ingest` for the keys runtime.exs copies there): `load/0` merges the
  stored values at boot, right after the migrations (before the subtrees that read them start); `update/1` applies a
  change on every node at once, so `:live` settings take effect immediately and `:restart` ones at the next start.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.Config

  # runtime.exs copies these boot keys into `config :ket, :ingest` under the second name
  @ingest [
    ingest_trusted_proxies: :trusted_proxies,
    ingest_skew_threshold_ms: :skew_threshold_ms,
    ingest_sync_hook_max_ms: :sync_hook_max_ms,
    ingest_region_header: :region_header,
    ingest_region_subdivision_header: :region_subdivision_header,
    wal_max_bytes: :wal_max_bytes,
    crash_spool_max_bytes: :crash_spool_max_bytes,
    crash_spool_retention_s: :crash_spool_retention_s
  ]

  @doc false
  # A boot start function (`Ket.Boot.child_specs/1`) that merges the stored values and returns :ignore. Before the
  # migrations created the table (a node that does not migrate) or with the DB away, boot goes on with env/defaults.
  def load do
    apply_values(for {k, raw} <- stored(), {:ok, v} <- [parse_stored(k, raw)], do: {k, v})
    :ignore
  rescue
    e ->
      Logger.warning("instance settings not loaded: #{Exception.message(e)}")
      :ignore
  end

  @doc "Every setting: key, env var, type, effective value, default, source (env | instance | default), restart."
  @spec view() :: [map()]
  def view do
    rows = stored()
    boot = Application.get_env(:ket, :boot, [])

    for {key, applies} <- Config.instance_settings() do
      {var, type} = Config.var(key)

      source =
        cond do
          env_set?(var) -> "env"
          Map.has_key?(rows, key) -> "instance"
          true -> "default"
        end

      Map.merge(type_info(key, type), %{
        key: Atom.to_string(key),
        env_var: var,
        value: json(Keyword.get(boot, key, Config.default(key))),
        default: json(Config.default(key)),
        source: source,
        restart: applies == :restart
      })
    end
  end

  @doc """
  Stores `changes` (`%{key => JSON value | nil}`; nil clears back to the default) and applies them on every node.
  Every value is validated first; a key set by its env var is refused. Returns the audit diff `%{key => [old, new]}`.
  """
  @spec update(%{atom => term}) :: {:ok, map()} | {:error, String.t()}
  def update(changes) do
    editable = Keyword.keys(Config.instance_settings())

    with {:ok, parsed} <- validate(changes, editable) do
      rows = stored()
      diff = Map.new(parsed, fn {k, {raw, _}} -> {k, [rows[k], raw]} end)

      store(parsed)
      values = for {k, {_, v}} <- parsed, do: {k, v}

      # this node at once (the Op's answer shows the new values); the others once the rows are committed
      # shortcut: a rolled-back transaction leaves this node's env changed until the next boot; the only write in the
      # Op's transaction is this one, so only a DB failure here rolls back, and that fails before this line
      apply_values(values)

      Ket.Repo.after_commit(fn ->
        :erpc.multicast(Node.list(), __MODULE__, :apply_values, [values])
      end)

      {:ok, diff}
    end
  end

  defp validate(changes, editable) do
    Enum.reduce_while(changes, {:ok, []}, fn {key, value}, {:ok, acc} ->
      var = if key in editable, do: elem(Config.var(key), 0)

      cond do
        var == nil ->
          {:halt, {:error, "#{key}: not an instance setting"}}

        env_set?(var) ->
          {:halt, {:error, "#{var}: set in the environment, which overrides the instance value"}}

        value == nil ->
          {:cont, {:ok, [{key, {nil, Config.default(key)}} | acc]}}

        true ->
          parse_change(key, raw(value), acc)
      end
    end)
  end

  defp parse_change(key, raw, acc) do
    case Config.parse_setting(key, raw) do
      {:ok, v} -> {:cont, {:ok, [{key, {raw, v}} | acc]}}
      {:error, _} = e -> {:halt, e}
    end
  end

  defp store(parsed) do
    {set, clear} = Enum.split_with(parsed, fn {_, {raw, _}} -> raw != nil end)

    if set != [],
      do:
        Ket.Repo.insert_all(
          "instance_settings",
          for({k, {raw, _}} <- set, do: %{key: Atom.to_string(k), value: raw}),
          on_conflict: {:replace, [:value]},
          conflict_target: :key
        )

    keys = for {k, _} <- clear, do: Atom.to_string(k)
    if keys != [], do: Ket.Repo.delete_all(from(s in "instance_settings", where: s.key in ^keys))
  end

  @doc false
  # puts parsed values into this node's boot (and ingest) config; a key set by its env var keeps the env value
  def apply_values(values) do
    values = Enum.reject(values, fn {k, _} -> env_set?(elem(Config.var(k), 0)) end)
    Application.put_env(:ket, :boot, Keyword.merge(Application.get_env(:ket, :boot, []), values))

    ingest =
      for {k, v} <- values, name = @ingest[k], do: {name, v}

    if ingest != [],
      do:
        Application.put_env(
          :ket,
          :ingest,
          Keyword.merge(Application.get_env(:ket, :ingest, []), ingest)
        )

    :ok
  end

  defp stored do
    from(s in "instance_settings", select: {s.key, s.value})
    |> Ket.Repo.all()
    |> Enum.flat_map(fn {k, v} ->
      for {key, _} <- Config.instance_settings(), Atom.to_string(key) == k, do: {key, v}
    end)
    |> Map.new()
  end

  defp parse_stored(key, raw) do
    with {:error, msg} <- Config.parse_setting(key, raw) do
      Logger.warning("instance setting #{key} ignored: #{msg}")
      :error
    end
  end

  defp env_set?(var), do: String.trim(System.get_env(var) || "") != ""

  # JSON input in the text form of its env var
  defp raw(v) when is_list(v), do: Enum.map_join(v, ",", &to_string/1)
  defp raw(v), do: to_string(v)

  defp json(:docs_only), do: "docs-only"
  defp json(v) when is_atom(v) and not is_boolean(v) and not is_nil(v), do: Atom.to_string(v)
  defp json(v), do: v

  @enum_options %{
    geo_headers: ~w(auto off cloudflare vercel cloudfront fastly custom),
    geo_source: ~w(headers_then_geoip geoip headers),
    mcp_profile: ["full", "docs-only"],
    docs_auto_refresh: ~w(off daily weekly)
  }

  defp type_info(key, type) do
    case type do
      t when t in [:bool, :on_off] ->
        %{type: "bool"}

      :pos_int ->
        %{type: "integer", min: 1, unit: unit(Atom.to_string(key))}

      {:int, min, max} ->
        %{type: "integer", min: min, max: max, unit: unit(Atom.to_string(key))}

      :non_neg_int ->
        %{type: "integer", min: 0, unit: unit(Atom.to_string(key))}

      t when t in [:cidrs, :proxies, :ip_headers, :geo_custom_headers] ->
        %{type: "list"}

      t when is_map_key(@enum_options, t) ->
        %{type: "enum", options: Map.fetch!(@enum_options, t)}

      _ ->
        %{type: "string"}
    end
  end

  defp unit(k) do
    cond do
      String.ends_with?(k, "_bytes") or k == "workerd_memory_max" -> "bytes"
      String.ends_with?(k, "_mb") -> "MB"
      String.ends_with?(k, "_days") -> "days"
      String.ends_with?(k, "_ms") -> "ms"
      String.ends_with?(k, "_s") -> "s"
      true -> nil
    end
  end
end

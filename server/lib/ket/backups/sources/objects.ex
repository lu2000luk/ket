defmodule Ket.Backups.Sources.Objects do
  @moduledoc """
  The object, config and keyring sections of a backup (13 §3.2).

    * **Objects**: an instance backup copies every key of `Ket.Storage`; a scoped one the keys under its
      `<org>/<project>/<env>/` prefix plus the content-addressed objects its rows reference (`git_objects.storage_key`
      under `git-objects/<project>/`, the `script-bundles/`, `script-sources/` and `script-sourcemaps/` of its script
      and Elixir hook versions, the compiled UI Kit files under `ui/<project>/`). Objects are copied exactly as stored (`Ket.Storage.stream_raw/1`): a sealed
      (`KENC`) object stays sealed, so a shredded environment stays shredded. A referenced object that is gone is
      listed under `missing` (the run ends `ok_with_warnings`, 13 §4 step 4). Object garbage collection is held
      for the run (`Ket.Storage.hold_gc/1`).
    * **Config** (instance backups): `config/instance.json`, the redacted boot config (`GET /_admin/config`) and the
      `KET_*` variables read. A restore never applies it; it prints the differences.
    * **Keyring** (`include.keyring`): `keyring/keyring.json`, the `KET_ENCRYPTION_KEYS` entries, inside the
      encrypted payload only (13 §5.9; the run refuses it without a passphrase recipient).
  """

  alias Ket.Backups.Sources.AppDB
  alias Ket.Backups.Tables

  @doc """
  The keys an object section copies, `{keys, missing}`: listed keys plus referenced ones; `missing` are referenced
  keys the store does not hold. `ctx`: `%{snap, sets, scope, columns}` (`scope` with prefixed ids).
  """
  @spec keys(map) :: {[String.t()], [String.t()]}
  def keys(ctx) do
    listed =
      case prefix(ctx.scope) do
        nil -> ok_list(Ket.Storage.list_all())
        p -> ok_list(Ket.Storage.list(p, limit: :infinity))
      end

    present = MapSet.new(listed)
    refs = referenced(ctx)
    extra = Enum.reject(refs, &MapSet.member?(present, &1))
    {found, missing} = Enum.split_with(extra, &exists?/1)
    {Enum.sort(listed ++ found), Enum.sort(missing)}
  end

  defp ok_list({:ok, keys}), do: keys
  defp ok_list(_), do: []

  defp exists?(key), do: match?({:ok, _}, Ket.Storage.stream_raw(key))

  defp prefix(%{kind: :instance}), do: nil
  defp prefix(%{kind: :org, org_id: o}), do: o
  defp prefix(%{kind: :project, org_id: o, project_id: p}), do: "#{o}/#{p}"
  defp prefix(%{kind: :env, org_id: o, project_id: p, env_id: e}), do: "#{o}/#{p}/#{e}"

  # content-addressed objects the scope's rows reference
  defp referenced(ctx) do
    conn = ctx.snap.conn

    git =
      for [k] <- rows(conn, ctx, "git_objects", ~s("storage_key"), ~s("storage_key" IS NOT NULL)),
          is_binary(k),
          do: k

    scripts =
      for row <-
            rows(
              conn,
              ctx,
              "script_versions",
              ~s("bundle_sha256", "source_sha256", "sourcemap_sha256"),
              nil
            ),
          {kind, sha} <- Enum.zip(~w(script-bundles script-sources script-sourcemaps), row),
          sha != nil,
          do: "#{kind}/#{hex(sha)}"

    hooks =
      for [sha] <- rows(conn, ctx, "elixir_hook_versions", ~s("bundle_sha256"), nil),
          is_binary(sha),
          do: "script-bundles/#{sha}"

    # the compiled UI Kit files of the scope's projects (19 §4.3: `ui/<project>/<sha256>.<ext>`)
    ui =
      for [p] <- rows(conn, ctx, "ui_items", ~s(DISTINCT "project_id"), nil),
          key <-
            ok_list(Ket.Storage.list("ui/" <> Ket.ID.encode("prj", raw(p)), limit: :infinity)),
          do: key

    Enum.uniq(git ++ scripts ++ hooks ++ ui)
  end

  defp raw({:blob, bin}), do: bin
  defp raw(bin), do: bin

  defp rows(conn, ctx, table, select, extra) do
    if Map.has_key?(ctx.columns, table) do
      where =
        [Tables.scope_sql(table, ctx.sets, ctx.columns), extra]
        |> Enum.reject(&is_nil/1)
        |> then(&if &1 == [], do: "", else: " WHERE " <> Enum.join(&1, " AND "))

      AppDB.query!(conn, ~s(SELECT #{select} FROM "#{table}"#{where})).rows
    else
      []
    end
  end

  defp hex({:blob, bin}), do: hex(bin)
  defp hex(<<_::256>> = bin), do: Base.encode16(bin, case: :lower)
  defp hex(text) when is_binary(text), do: String.downcase(text)

  @doc """
  The object entries (lazy) of `keys`; a key gone by the time it is read is reported through `missing.(key)`,
  each entry's bytes through `bytes.(n)`.
  """
  @spec entries([String.t()], (String.t() -> any), (non_neg_integer -> any)) :: Enumerable.t()
  def entries(keys, missing, bytes) do
    Stream.flat_map(keys, fn key ->
      case Ket.Storage.stream_raw(key) do
        {:ok, stream} ->
          [
            %{
              begin: %{path: "objects/" <> key, source: "objects", key: key, codec: "raw"},
              data: Stream.each(stream, &bytes.(byte_size(&1)))
            }
          ]

        {:error, _} ->
          missing.(key)
          []
      end
    end)
  end

  @doc "The `config/instance.json` entry: the redacted boot config and the `KET_*` variables read."
  @spec config_entry() :: map
  def config_entry do
    config =
      Application.get_env(:ket, :boot, [])
      |> Ket.Config.redact()
      |> Map.new(fn {k, v} -> {to_string(k), json_safe(v)} end)

    json = Jason.encode!(%{"config" => config, "envVars" => Ket.Config.env_vars()})
    %{begin: %{path: "config/instance.json", source: "config", codec: "raw"}, data: [json]}
  end

  @doc "The `keyring/keyring.json` entry: every configured keyring key (inside the encrypted payload only)."
  @spec keyring_entry() :: map
  def keyring_entry do
    keys = for {kid, key} <- Ket.Vault.keys(), do: %{"kid" => kid, "key" => Base.encode64(key)}

    %{
      begin: %{path: "keyring/keyring.json", source: "keyring", codec: "raw"},
      data: [Jason.encode!(%{"keys" => keys})]
    }
  end

  defp json_safe(v) when is_tuple(v) or is_pid(v) or is_function(v) or is_reference(v),
    do: inspect(v)

  defp json_safe(v) when is_list(v), do: Enum.map(v, &json_safe/1)
  defp json_safe(%{__struct__: _} = v), do: inspect(v)
  defp json_safe(v) when is_map(v), do: Map.new(v, fn {k, x} -> {to_string(k), json_safe(x)} end)
  defp json_safe(v), do: v
end

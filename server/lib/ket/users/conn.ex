defmodule Ket.Users.Conn do
  @moduledoc false
  # ClickHouse settings of the statements that name their database (squash, unmerge, linked reads): the call's
  # `opts` (`:conn`, `:database`, `:cluster`), then `config :ket, Ket.Users, ch:, database:, cluster:` (`ch:` is also
  # the `Ket.Users.Identity` pool), then the boot config (`KET_CH_URL` path, `KET_CH_CLUSTER`).
  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc false
  # %{conn, db, cluster}; `default` is the pool when neither opts nor config name one
  def ch(opts, default) do
    env = Application.get_env(:ket, Ket.Users, [])
    boot = Application.get_env(:ket, :boot, [])
    db = opts[:database] || env[:database] || database(boot[:ch_url])
    cluster = Keyword.get(opts, :cluster, env[:cluster] || boot[:ch_cluster])

    for id <- [db, cluster],
        id,
        not Regex.match?(@ident, id),
        do: raise(ArgumentError, "unsafe identifier #{inspect(id)}")

    %{conn: opts[:conn] || env[:ch] || default, db: db, cluster: cluster}
  end

  # the database `Ket.Analytics.CH.Migrator` created for the URL's path; `ket` when the URL names none
  defp database(url) do
    case url && URI.parse(url).path do
      p when p in [nil, "", "/"] -> "ket"
      p -> String.trim_leading(p, "/")
    end
  end

  @doc false
  # `env_...` / `usr_...` id -> UUID string
  def uuid(id, prefix) do
    with {:ok, bin} <- Ket.ID.decode(id, prefix),
         {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "expected a #{prefix}_ id")}
    end
  end

  @doc false
  def id(uuid, prefix), do: Ket.ID.encode(prefix, Ecto.UUID.dump!(uuid))

  @doc false
  # a ClickHouse string literal
  def lit(s),
    do: "'" <> (s |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")) <> "'"
end

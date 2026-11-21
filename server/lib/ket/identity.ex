defmodule Ket.Identity do
  @moduledoc """
  Identity resolution (02 §8). This part: the daily literal-mapping squash (`Ket.Identity.Squash`, §8.4), unmerge
  (`Ket.Identity.Unmerge`, §8.2) and the read-only linked-environment reads (`Ket.Identity.Links`, §8.6, OD-31).

  ClickHouse settings come from the call's `opts`, then `config :ket, Ket.Identity, conn:, database:, cluster:`, then
  the boot config (`KET_CH_URL` path, `KET_CH_CLUSTER`).
  """
  use Boundary,
    deps: [Ket.Error, Ket.ID, Ket.Tenancy, Ket.UserKV],
    exports: [Squash, Unmerge, Links]

  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/

  @doc false
  # %{conn, db, cluster}; `default` is the pool when neither opts nor config name one
  def ch(opts, default) do
    env = Application.get_env(:ket, __MODULE__, [])
    boot = Application.get_env(:ket, :boot, [])
    db = opts[:database] || env[:database] || database(boot[:ch_url])
    cluster = Keyword.get(opts, :cluster, env[:cluster] || boot[:ch_cluster])

    for id <- [db, cluster],
        id,
        not Regex.match?(@ident, id),
        do: raise(ArgumentError, "unsafe identifier #{inspect(id)}")

    %{conn: opts[:conn] || env[:conn] || default, db: db, cluster: cluster}
  end

  # the database `Ket.CH.Migrator` created for the URL's path; `ket` when the URL names none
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

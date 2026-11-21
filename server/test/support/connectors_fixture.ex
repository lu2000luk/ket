defmodule Ket.Test.ConnectorsFixture do
  @moduledoc """
  Shared setup of the connector tests: an org with a production and a staging environment, an org admin, egress
  exemptions for the fakes (`127.0.0.1`) and the dev-deps Postgres host, and a throwaway Postgres database on the
  dev-deps server (`pg_db/0`, dropped by `drop_pg/1`).
  """
  use Boundary, check: [in: false, out: false]

  alias Ket.{Actor, Repo, Tenancy}
  alias Ket.Tenancy.{Member, Membership}

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  def pg_host, do: @host

  def tenancy do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, stg} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "stg", name: "S", kind: :staging})

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    %{
      org: org.id,
      project: prj.id,
      env: prod.id,
      staging: stg.id,
      member: mem.id,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id}
    }
  end

  @doc """
  Exempts the fakes and the dev-deps host from the egress guard for the test; the returned `on_exit` callback
  restores the env and stops every connector pool.
  """
  def allow_hosts(extra \\ []) do
    previous = Application.get_env(:ket, Ket.Connectors)
    Application.put_env(:ket, Ket.Connectors, [allow_hosts: ["127.0.0.1", @host]] ++ extra)

    fn ->
      # pools of a finished test would keep reconnecting to fakes and databases that are gone
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ket.Connectors.Pools),
          do: DynamicSupervisor.terminate_child(Ket.Connectors.Pools, pid)

      if previous,
        do: Application.put_env(:ket, Ket.Connectors, previous),
        else: Application.delete_env(:ket, Ket.Connectors)
    end
  end

  @doc "Creates a fresh database on the dev-deps Postgres: `%{database, admin}` (`admin` a Postgrex conn to it)."
  def pg_db do
    name = "ket_cnn_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    {:ok, root} = Postgrex.start_link(conn_opts("postgres"))
    Postgrex.query!(root, "CREATE DATABASE #{name}", [])
    GenServer.stop(root)
    {:ok, admin} = Postgrex.start_link(conn_opts(name))
    %{database: name, admin: admin}
  end

  # `admin` is linked to the test process and already gone when on_exit runs
  def drop_pg(%{database: name}) do
    {:ok, root} = Postgrex.start_link(conn_opts("postgres"))
    Postgrex.query!(root, "DROP DATABASE IF EXISTS #{name} WITH (FORCE)", [])
    GenServer.stop(root)
  end

  defp conn_opts(db),
    do: [hostname: @host, port: 15_432, username: "ket", password: "ket", database: db]
end

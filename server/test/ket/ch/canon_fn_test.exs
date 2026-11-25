defmodule Ket.CH.CanonFnTest do
  # KET_CH_CANON_FN end to end: config parse -> boot migration creates that function -> queries call it.
  # Never touches the server-global default `ket_canon` (other installs on the dev ClickHouse use it).
  use ExUnit.Case, async: false

  alias Ket.Analytics.CH, as: AnalyticsCH
  alias Ket.Query
  alias Ket.Query.Executor

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @ch "http://ket:ket@#{@host}:18123"
  @conn [hostname: @host, port: 18_123, username: "ket", password: "ket"]

  setup do
    db = "fcanon_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    boot = Application.get_env(:ket, :boot, [])
    flag = :persistent_term.get({Ket.Boot, :migrated}, false)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      :persistent_term.put({Ket.Boot, :migrated}, flag)
      {:ok, c} = Ch.start_link(@conn)

      for f <- ["ket_canon_#{db}", "ket_canon_#{db}_b"],
          do: Ch.query!(c, "DROP FUNCTION IF EXISTS #{f}")

      Ch.query!(c, "DROP DATABASE IF EXISTS #{db}")
    end)

    {:ok, conn} = Ch.start_link(@conn)
    %{db: db, boot: boot, conn: conn}
  end

  defp exists?(conn, name) do
    %{rows: [[n]]} =
      Ch.query!(conn, "SELECT count() FROM system.functions WHERE name = {n:String}", %{
        "n" => name
      })

    n == 1
  end

  test "KET_CH_CANON_FN is parsed, defaulted and validated" do
    assert {:ok, c} = Ket.Config.from_env(%{"KET_CH_CANON_FN" => "ket_canon_b"})
    assert c[:ch_canon_fn] == "ket_canon_b"
    assert {:ok, c} = Ket.Config.from_env(%{})
    assert c[:ch_canon_fn] == "ket_canon"

    for bad <- ["ket-canon", "1abc", "a b", "x;DROP", String.duplicate("a", 65)] do
      assert {:error, "KET_CH_CANON_FN: expected a ClickHouse identifier" <> _} =
               Ket.Config.from_env(%{"KET_CH_CANON_FN" => bad})
    end
  end

  test "the boot migration creates the configured function and compiled queries call it", ctx do
    name = "ket_canon_#{ctx.db}"
    url = "#{@ch}/#{ctx.db}"
    Application.put_env(:ket, :boot, Keyword.put(ctx.boot, :ch_canon_fn, name))

    boot = [roles: [:jobs], auto_migrate: true, app_db_url: nil, ch_url: url, ch_canon_fn: name]
    assert Ket.Boot.migrate(boot) == :ignore
    assert exists?(ctx.conn, name)

    assert Query.canon_fn() == name
    assert {:ok, %{canon_fn: ^name}} = Query.Ctx.new(env_id: Ecto.UUID.generate())

    ast = %{
      "kind" => "funnel",
      "date_range" => %{"from" => "-30d", "to" => nil},
      "series" => [%{"event" => "a"}, %{"event" => "b"}]
    }

    {:ok, [c | _]} = Query.compile(ast, env_id: Ecto.UUID.generate(), database: ctx.db)
    assert c.sql =~ "#{name}(user_id)"
    refute c.sql =~ "ket_canon(user_id)"
    assert {:ok, %Ket.Query.Result{}} = Executor.run(c, conn: ctx.conn)
  end

  test "a name set after the first migration is created on the next boot; an existing one is kept",
       ctx do
    url = "#{@ch}/#{ctx.db}"
    a = "ket_canon_#{ctx.db}"
    b = "ket_canon_#{ctx.db}_b"

    assert AnalyticsCH.migrate(url, nil, canon_fn: a) != []
    refute exists?(ctx.conn, b)

    assert AnalyticsCH.migrate(url, nil, canon_fn: b) == []
    assert exists?(ctx.conn, b)
    assert exists?(ctx.conn, a)
  end
end

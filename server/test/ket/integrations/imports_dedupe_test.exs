defmodule Ket.Integrations.ImportsDedupeTest do
  # #243 (12 §9.4) `prefer_sdk` on DuckDB (a temp file, the real migrations, so `events.source` too): an imported
  # event is dropped only when a Ket SDK event of the same user and name lies within 2 s; events another import
  # stored never count. The SQL of every dialect is pinned in Ket.Integrations.ImportsGoldenTest.
  use ExUnit.Case, async: false

  import Ket.DuckDBFixture, only: [q: 2]

  alias Ket.Integrations.Imports.Dedupe

  setup do
    fx = Ket.DuckDBFixture.start()
    Ket.Analytics.put_backend(:duckdb)
    fx
  end

  test "drops SDK twins within 2 s of the same user and name", %{duck: duck} do
    env = Ket.ID.generate("env")
    {:ok, bin} = Ket.ID.decode(env, "env")
    envu = Ecto.UUID.load!(bin)

    stored = fn name, did, at, source ->
      q(duck, """
      INSERT INTO events (env_id, ts, event, uuid, distinct_id, source)
      VALUES ('#{envu}', TIMESTAMP '#{at}', '#{name}', uuid(), '#{did}', '#{source}')
      """)
    end

    stored.("$pageview", "u1", "2026-12-01 10:00:01.500", "sdk")
    stored.("$pageview", "u2", "2026-12-01 10:00:10", "sdk")
    stored.("$pageview", "u3", "2026-12-01 10:00:00", "import:posthog")

    ev = fn id, name, who ->
      Map.merge(%{"uuid" => id, "event" => name, "ts" => "2026-12-01T10:00:00.000Z"}, who)
    end

    events = [
      ev.("e1", "$pageview", %{"anonymous_id" => "u1"}),
      ev.("e2", "$pageview", %{"anonymous_id" => "u2"}),
      ev.("e3", "signup", %{"anonymous_id" => "u1"}),
      ev.("e4", "$pageview", %{"anonymous_id" => "u3"}),
      ev.("e5", "$pageview", %{"app_user_id" => "u1", "anonymous_id" => "other"})
    ]

    {kept, dropped} = Dedupe.drop(env, events, conn: duck, database: "ket")
    assert dropped == 2
    assert Enum.map(kept, & &1["uuid"]) == ~w(e2 e3 e4)

    # nothing to look up: nothing dropped
    assert Dedupe.drop(env, [], conn: duck) == {[], 0}
  end
end

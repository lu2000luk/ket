defmodule Ket.Connectors.MongoDBTest do
  # The mongodb connector against an Elixir MongoDB wire fake (03 §12.2, Milestone B ruling: no container): the
  # read / write method split, $out / $merge, extended JSON, caps, maxTimeMS, connectors.test.
  use Ket.RepoCase, async: false

  alias Ket.{Connectors, Ops}
  alias Ket.Test.{ConnectorsFixture, FakeMongo}

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())

    users =
      for i <- 1..30,
          do: %{
            "_id" => Mongo.object_id(),
            "n" => i,
            "plan" => if(rem(i, 2) == 0, do: "pro", else: "free"),
            "seen" => ~U[2026-03-01 10:00:00.000Z]
          }

    mongo = FakeMongo.start(%{"users" => users})
    on_exit(fn -> FakeMongo.stop(mongo) end)

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{
        project_id: c.project,
        name: "docs",
        kind: "mongodb"
      })

    Map.merge(c, %{mongo: mongo, users: users})
  end

  defp configure(c, params \\ %{}) do
    Ops.run(
      "connectors.configure",
      c.admin,
      Map.merge(
        %{env_id: c.env, id: "docs", url: "mongodb://127.0.0.1:#{c.mongo.port}/app"},
        params
      )
    )
  end

  defp m(c, method, coll, args, opts \\ []),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: c.env},
        "docs",
        "collection." <> method,
        %{"collection" => coll, "args" => args},
        opts
      )

  test "reads: find, findOne, counts, distinct and aggregate", c do
    assert {:ok, %{settings: %{"database" => "app"}}} = configure(c)

    assert {:ok, docs} =
             m(c, "find", "users", [%{"plan" => "pro"}, %{"sort" => %{"n" => -1}, "limit" => 3}])

    assert Enum.map(docs, & &1["n"]) == [30, 28, 26]
    [first | _] = docs
    assert first["seen"] == "2026-03-01T10:00:00.000Z"
    assert is_binary(first["_id"]) and byte_size(first["_id"]) == 24

    # ObjectIds round-trip as {"$oid": hex}
    assert {:ok, %{"n" => 30}} = m(c, "findOne", "users", [%{"_id" => %{"$oid" => first["_id"]}}])
    assert {:ok, nil} = m(c, "findOne", "users", [%{"n" => 999}])

    assert {:ok, [%{"n" => 5} = only]} =
             m(c, "find", "users", [%{"n" => 5}, %{"projection" => %{"n" => 1, "_id" => 0}}])

    assert map_size(only) == 1

    # max_rows caps find
    assert {:ok, ten} = m(c, "find", "users", [%{}], max_rows: 10)
    assert length(ten) == 10

    assert {:ok, 15} = m(c, "countDocuments", "users", [%{"plan" => "free"}])
    assert {:ok, 30} = m(c, "estimatedDocumentCount", "users", [])
    assert {:ok, values} = m(c, "distinct", "users", ["plan", %{"n" => %{"$lte" => 4}}])
    assert Enum.sort(values) == ["free", "pro"]

    assert {:ok, [%{"_id" => "pro", "total" => 15}]} =
             m(c, "aggregate", "users", [
               [
                 %{"$match" => %{"plan" => "pro"}},
                 %{"$group" => %{"_id" => "$plan", "total" => %{"$sum" => 1}}}
               ]
             ])

    # reads carry maxTimeMS (the statement timeout) and aggregate gets a closing $limit
    {"find", find} = c.mongo |> FakeMongo.commands() |> Enum.find(&(elem(&1, 0) == "find"))
    assert find["maxTimeMS"] == 2000 and find["singleBatch"] == true

    {"aggregate", agg} =
      c.mongo |> FakeMongo.commands() |> Enum.filter(&(elem(&1, 0) == "aggregate")) |> List.last()

    assert List.last(agg["pipeline"]) == %{"$limit" => 1000}
  end

  test "writes need write access; $out and $merge are writes", c do
    {:ok, _} = configure(c)

    assert {:error, %{code: :forbidden, details: %{reason: "read_only"}}} =
             m(c, "insertOne", "users", [%{"n" => 31}], access: :write)

    assert {:error, %{code: :forbidden, message: "mongodb insertOne needs write access"}} =
             m(c, "insertOne", "users", [%{"n" => 31}])

    assert {:error, %{code: :forbidden, message: "mongodb aggregate with $out" <> _}} =
             m(c, "aggregate", "users", [[%{"$match" => %{}}, %{"$out" => "copy"}]])

    {:ok, _} = configure(c, %{mode: "read_write"})
    w = &m(c, &1, "users", &2, access: :write)

    assert {:ok, %{insertedId: id}} =
             w.("insertOne", [%{"n" => 31, "at" => %{"$date" => "2026-04-01T00:00:00Z"}}])

    assert [%{"n" => 31, "at" => %DateTime{}}] =
             c.mongo |> FakeMongo.collection("users") |> Enum.filter(&(&1["n"] == 31))

    assert {:ok, %{"n" => 31}} = m(c, "findOne", "users", [%{"_id" => %{"$oid" => id}}])

    assert {:ok, %{insertedIds: [_, _], insertedCount: 2}} =
             w.("insertMany", [[%{"n" => 32}, %{"n" => 33}]])

    assert {:ok, %{matched: 15, modified: 15, upsertedId: nil}} =
             w.("updateMany", [%{"plan" => "pro"}, %{"$set" => %{"plan" => "team"}}])

    assert {:ok, %{matched: 0, modified: 0, upsertedId: up}} =
             w.("updateOne", [%{"n" => 99}, %{"$set" => %{"plan" => "x"}}, %{"upsert" => true}])

    assert is_binary(up)

    assert {:error, %{code: :invalid_input}} = w.("replaceOne", [%{"n" => 1}, %{"$set" => %{}}])

    assert {:ok, %{matched: 1, modified: 1}} =
             w.("replaceOne", [%{"n" => 1}, %{"n" => 1, "plan" => "solo"}])

    assert {:ok, %{deleted: 1}} = w.("deleteOne", [%{"plan" => "team"}])
    assert {:ok, %{deleted: 14}} = w.("deleteMany", [%{"plan" => "team"}])

    assert {:ok, []} =
             w.("aggregate", [[%{"$match" => %{"plan" => "free"}}, %{"$out" => "free_users"}]])

    assert length(FakeMongo.collection(c.mongo, "free_users")) == 14

    # read access on a read_write config still refuses write methods
    assert {:error, %{code: :forbidden}} = m(c, "deleteMany", "users", [%{}])
  end

  test "maxTimeMS, invalid input and connectors.test", c do
    {:ok, _} = configure(c, %{statement_timeout_ms: 30})
    assert {:error, %{code: :deadline_exceeded}} = m(c, "find", "slow", [%{}])

    assert {:error, %{code: :invalid_input}} = m(c, "drop", "users", [])
    assert {:error, %{code: :invalid_input}} = m(c, "find", "$cmd", [%{}])

    assert {:error, %{code: :invalid_input}} =
             m(c, "find", "users", [%{"_id" => %{"$oid" => "zz"}}])

    assert {:error, %{code: :invalid_input}} = m(c, "find", "users", [%{}, 5])

    assert {:error, %{code: :invalid_input}} =
             Connectors.query(
               %{org_id: c.org, project_id: c.project, env_id: c.env},
               "docs",
               "sql.query",
               %{}
             )

    assert {:ok, %{ok: true, status: "ok"}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "docs"})

    assert {:ok, %{result: [%{"n" => 1}]}} =
             Ops.run("connectors.query", c.admin, %{
               env_id: c.env,
               id: "docs",
               kind_op: "collection.find",
               payload: %{
                 "collection" => "users",
                 "args" => [%{"n" => 1}, %{"projection" => %{"n" => 1, "_id" => 0}}]
               }
             })
  end

  test "settings are validated", c do
    assert {:error, %{code: :invalid_input, message: "settings.database is required" <> _}} =
             configure(c, %{url: "mongodb://127.0.0.1:#{c.mongo.port}"})

    assert {:error, %{code: :invalid_input, message: "credentials need both" <> _}} =
             Ops.run("connectors.configure", c.admin, %{
               env_id: c.env,
               id: "docs",
               settings: %{"host" => "127.0.0.1", "database" => "app"},
               credentials: %{"username" => "u"}
             })
  end
end

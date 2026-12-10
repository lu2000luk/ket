defmodule KetSdk.AnnotationsTest do
  # 22 §20 (#431): annotations through the configured adapter, answered by the test.
  use ExUnit.Case, async: true

  alias KetSdk.{Annotations, FakeAdapter, JSON}

  setup do
    name = :"ket_ann_#{System.unique_integer([:positive])}"

    start_supervised!(
      {KetSdk,
       name: name,
       key: "ket_sk_test",
       host: "http://ket.test/",
       adapter: {FakeAdapter, self()},
       crashes: false,
       flush_interval: 60_000,
       shutdown_timeout: 100}
    )

    %{name: name}
  end

  test "create posts to the key's project; list reads one page", %{name: name} do
    row = ~s({"id":"ann_1","text":"Deployed","tags":["ci"]})

    t =
      Task.async(fn ->
        Annotations.create(name, text: "Deployed", at: ~U[2026-12-01 10:00:00Z], env: nil)
      end)

    assert_receive {:ket_req, from, req}
    assert req.method == :post
    assert req.url == "http://ket.test/api/v1/projects/current/annotations"
    assert {"authorization", "Bearer ket_sk_test"} in req.headers

    assert {:ok,
            %{"text" => "Deployed", "starts_at" => "2026-12-01T10:00:00.000Z", "env_id" => nil} =
              body} =
             JSON.decode(IO.iodata_to_binary(req.body))

    assert map_size(body) == 3
    FakeAdapter.reply(from, {:ok, 201, [], row})
    assert {:ok, %{"id" => "ann_1"}} = Task.await(t)

    t = Task.async(fn -> Annotations.list(name, tags: ["a,b"], env: "production") end)
    assert_receive {:ket_req, from, req}
    assert %URI{path: "/api/v1/projects/current/annotations", query: q} = URI.parse(req.url)
    assert %{"env_id" => "production", "tags" => ~s(["a,b"])} = URI.decode_query(q)
    FakeAdapter.reply(from, {:ok, 200, [], ~s({"annotations":[#{row}],"next":null})})
    assert {:ok, [%{"id" => "ann_1"}]} = Task.await(t)
  end

  test "an error status returns its detail", %{name: name} do
    t = Task.async(fn -> Annotations.create(name, text: "x") end)
    assert_receive {:ket_req, from, _}
    FakeAdapter.reply(from, {:ok, 403, [], ~s({"detail":"missing insights:write"})})
    assert {:error, {403, "missing insights:write"}} = Task.await(t)
  end
end

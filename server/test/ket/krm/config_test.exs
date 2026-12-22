defmodule Ket.Krm.ConfigTest do
  # 26 §5.2: config resolution (defaults < env < profiles < monitor < krm.toml overrides on defaults only), locks,
  # validation, canonical hashing and diffs; pure functions over the bundled schema.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.Krm.Config

  @durations ~w(2s 5s 10s 20s 30s 1m)

  test "the built-in defaults are a valid config and the schema is the agent's" do
    assert Config.check(Config.defaults()) == []
    assert Config.defaults()["flush_interval"] in ["10s", 10_000]

    shared = Path.expand("../../../../packages/krm/config.schema.json", __DIR__)

    if File.exists?(shared),
      do:
        assert(
          Jason.decode!(File.read!(shared)) == Config.schema(),
          "re-copy packages/krm/config.schema.json"
        )
  end

  test "process watches and container sockets are checked as the agent checks them" do
    check = fn collectors ->
      Config.defaults() |> Config.merge(%{"collectors" => collectors}) |> Config.check()
    end

    paths = fn collectors -> for p <- check.(collectors), do: p.path end

    watch = fn attrs ->
      Map.merge(%{"name" => "db", "match" => %{"name" => "postgres"}}, attrs)
    end

    watches = fn list -> %{"process_watch" => %{"watches" => list}} end

    assert check.(
             watches.([
               watch.(%{"aggregate" => "each"}),
               watch.(%{"name" => "api", "match" => %{"pidfile" => "/x"}})
             ])
           ) == []

    assert paths.(watches.([watch.(%{}), watch.(%{})])) == [
             "collectors.process_watch.watches.1.name"
           ]

    assert paths.(watches.([watch.(%{"match" => %{}})])) == [
             "collectors.process_watch.watches.0.match"
           ]

    assert paths.(watches.([watch.(%{"match" => %{"exe" => "/a(/"}})])) == [
             "collectors.process_watch.watches.0.match.exe"
           ]

    assert paths.(
             Map.put(
               watches.([watch.(%{"match" => %{"container" => "web"}})]),
               "containers",
               %{"enabled" => false}
             )
           ) == ["collectors.process_watch.watches.0.match.container"]

    # the schema's own rules: a name, a known aggregate, the bounds of top_n and ports
    assert [_] = check.(watches.([%{"match" => %{"name" => "x"}}]))
    assert [_] = check.(watches.([watch.(%{"aggregate" => "avg"})]))
    assert ["collectors.processes.top_n"] = paths.(%{"processes" => %{"top_n" => 101}})
    assert [_] = check.(%{"tcp" => %{"ports" => [0]}})

    assert check.(%{"systemd" => %{"max_items" => 700}, "gpu" => %{"max_processes" => 5}}) == []
    assert ["collectors.gpu.max_items"] = paths.(%{"gpu" => %{"max_items" => 0}})

    assert [%{path: "collectors.processes.max_items", message: "the processes" <> _}] =
             check.(%{"processes" => %{"max_items" => 5}})

    sockets = [
      "unix:///run/podman/podman.sock",
      "npipe:////./pipe/docker_engine",
      "http://h:1",
      "tcp://h:1"
    ]

    assert paths.(%{"containers" => %{"sockets" => sockets, "labels" => ["app", "/a(/"]}}) == [
             "collectors.containers.sockets.3",
             "collectors.containers.labels.1"
           ]
  end

  property "the highest level that sets a key wins and names the source" do
    check all(
            env <- one_of([constant(nil), member_of(@durations)]),
            p1 <- one_of([constant(nil), member_of(@durations)]),
            p2 <- one_of([constant(nil), member_of(@durations)]),
            mon <- one_of([constant(nil), member_of(@durations)])
          ) do
      layers =
        for {label, v} <- [
              {"env", env},
              {"profile:krp_a", p1},
              {"profile:krp_b", p2},
              {"monitor", mon}
            ],
            do: {label, if(v, do: %{"flush_interval" => v}, else: %{})}

      res = Config.resolve(layers)

      {want, source} =
        Enum.reduce(layers, {Config.defaults()["flush_interval"], "default"}, fn
          {label, %{"flush_interval" => v}}, _ -> {v, label}
          _, acc -> acc
        end)

      assert res.config["flush_interval"] == want
      assert res.sources["flush_interval"] == source
      assert res.effective == res.config
    end
  end

  test "objects merge per key; a null in a level leaves the level below in place" do
    res =
      Config.resolve([
        {"env", %{"labels" => %{"dc" => "fra1", "role" => "db"}, "flush_interval" => "20s"}},
        {"profile:krp_a", %{"labels" => %{"role" => "web"}}},
        {"monitor", %{"flush_interval" => nil, "labels" => %{"dc" => nil}}}
      ])

    assert res.config["labels"] == %{"dc" => "fra1", "role" => "web"}
    assert res.config["flush_interval"] == "20s"
    assert res.sources["labels.role"] == "profile:krp_a"
    assert res.sources["labels.dc"] == "env"
    assert res.sources["flush_interval"] == "env"
    assert res.sources["max_series"] == "default"

    # patches drop keys from a level's own partial config
    assert Config.merge(%{"labels" => %{"dc" => "x"}, "max_series" => 5}, %{
             "labels" => %{"dc" => nil},
             "max_series" => nil
           }) ==
             %{"labels" => %{}}
  end

  property "local overrides apply only on server defaults and never on locked keys" do
    check all(
            lock <- member_of(["none", "all", ["flush_interval"], ["retention"], []]),
            server_set <- boolean()
          ) do
      layers = [
        {"monitor",
         Map.merge(%{"lock" => lock}, if(server_set, do: %{"flush_interval" => "30s"}, else: %{}))}
      ]

      res = Config.resolve(layers, %{"flush_interval" => "5s"})

      expected =
        cond do
          Config.locked?(lock, "flush_interval") -> "locked"
          server_set -> "server_set"
          true -> :applied
        end

      if expected == :applied do
        assert res.local.applied == ["flush_interval"]
        assert res.effective["flush_interval"] == "5s"
        assert res.sources["flush_interval"] == "local"
      else
        assert [%{key: "flush_interval", reason: ^expected}] = res.local.ignored
        assert res.effective["flush_interval"] == res.config["flush_interval"]
      end

      # the agent receives levels 1-4 only
      refute res.config["flush_interval"] == "5s"
    end
  end

  test "a lock path locks every key under it; unknown and invalid overrides are ignored" do
    res =
      Config.resolve(
        [{"monitor", %{"lock" => ["collectors.cpu"]}}],
        %{
          "collectors.cpu.interval" => "5s",
          "collectors.disk.interval" => "60s",
          "no_such_key" => 1,
          "max_batch_series" => 0
        }
      )

    assert res.local.applied == ["collectors.disk.interval"]
    assert res.effective["collectors"]["disk"]["interval"] == "60s"

    reasons = Map.new(res.local.ignored, &{&1.key, &1.reason})

    assert reasons == %{
             "collectors.cpu.interval" => "locked",
             "no_such_key" => "invalid",
             "max_batch_series" => "invalid"
           }
  end

  test "validation: schema problems and the agent's semantic rules, by dotted path" do
    assert [%{path: _, message: _} | _] = Config.check_partial(%{"flush_interval" => true})
    assert [_ | _] = Config.check_partial(%{"nope" => 1})
    assert Config.check_partial(%{"collectors" => %{"disk" => %{"interval" => "60s"}}}) == []

    bad = Config.merge(Config.defaults(), %{"flush_interval" => "500ms"})
    assert Enum.any?(Config.check(bad), &(&1.path == "flush_interval"))

    labels = Map.new(1..33, &{"k#{&1}", "v"})
    bad = Config.merge(Config.defaults(), %{"labels" => labels})
    assert Enum.any?(Config.check(bad), &(&1.path == "labels"))

    assert Config.ms("100ms") == 100
    assert Config.ms("10s") == 10_000
    assert Config.ms(250) == 250
  end

  test "sha256 ignores key order; diff lists changed leaves" do
    a = %{"b" => 1, "a" => %{"y" => 2, "x" => 1}}
    b = %{"a" => %{"x" => 1, "y" => 2}, "b" => 1}
    assert Config.sha256(a) == Config.sha256(b)

    assert Config.diff(a, %{"a" => %{"x" => 1, "y" => 3}, "c" => true}) == [
             %{path: "a.y", op: "changed", from: 2, to: 3},
             %{path: "b", op: "removed", from: 1, to: nil},
             %{path: "c", op: "added", from: nil, to: true}
           ]
  end
end

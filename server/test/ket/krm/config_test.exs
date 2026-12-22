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

  # #549 (26 §7): the rules of the custom collectors, and each message's path

  defp custom(collector, value),
    do:
      Config.defaults()
      |> Config.merge(%{"collectors" => %{collector => value}})
      |> Config.check()
      |> Enum.map(& &1.path)
      |> Enum.map(&String.replace_prefix(&1, "collectors.#{collector}.", ""))
      |> Enum.sort()

  test "custom collectors: valid configs" do
    assert custom("exec", %{
             "commands" => [
               %{"name" => "q", "command" => ["queue", "--json"], "parse" => "json"}
               |> Map.merge(%{"json_paths" => %{"queue.depth" => "$.d"}, "timeout" => "5s"}),
               %{"name" => "n", "command" => ["/check_disk"], "parse" => "nagios"}
             ]
           }) == []

    assert custom("scrape", %{
             "targets" => [
               %{
                 "name" => "node",
                 "url" => "http://[::1]:9100/metrics",
                 "auth" => %{"username" => "a", "password" => "vault:p"},
                 "metric_relabel" => [
                   %{"action" => "drop", "source_labels" => ["__name__"], "regex" => "go_.*"}
                 ]
               }
             ]
           }) == []

    assert custom("checks", %{
             "checks" => [
               %{
                 "name" => "a",
                 "kind" => "http",
                 "url" => "https://x.test/",
                 "expect_body" => "/ok/"
               },
               %{"name" => "b", "kind" => "tcp", "host" => "db", "port" => 5432},
               %{"name" => "c", "kind" => "dns", "host" => "x.test", "server" => "[::1]:53"},
               %{"name" => "d", "kind" => "tls", "host" => "x.test", "interval" => "1h"},
               %{"name" => "e", "kind" => "ping", "host" => "10.0.0.1"}
             ]
           }) == []

    assert custom("logs", %{
             "files" => [
               %{"name" => "a", "paths" => ["/v/*.log"], "severity_from" => "/(WARN|ERROR)/"}
             ],
             "journald" => %{"matches" => ["_UID=0"]}
           }) == []

    assert custom("otlp_local", %{"enabled" => true, "grpc" => "127.0.0.1:4317"}) == []
  end

  test "custom collectors: what is refused, by path" do
    assert custom("exec", %{
             "deadline" => "5s",
             "metrics" => %{"krm.exec.up" => %{"interval" => "5s"}},
             "commands" => [
               %{"name" => "a", "command" => [""], "interval" => "10s", "timeout" => "20s"},
               %{"name" => "a", "command" => ["x"], "parse" => "json", "run_as" => "root"},
               %{"name" => "c", "command" => ["x"], "labels" => %{"monitor" => "x"}}
             ]
           }) == [
             "commands.0.command",
             "commands.0.timeout",
             "commands.1.json_paths",
             "commands.1.name",
             "commands.1.run_as",
             "commands.2.labels.monitor",
             "deadline",
             "metrics.krm.exec.up.interval"
           ]

    assert custom("scrape", %{
             "targets" => [
               %{"name" => "a", "url" => "ftp://x", "auth" => %{"username" => "u"}},
               %{
                 "name" => "b",
                 "url" => "http://x",
                 "metric_relabel" => [
                   %{"action" => "keep"},
                   %{"action" => "replace", "regex" => "("}
                 ]
               }
             ]
           }) == [
             "targets.0.auth",
             "targets.0.url",
             "targets.1.metric_relabel.0.source_labels",
             "targets.1.metric_relabel.1.regex",
             "targets.1.metric_relabel.1.target_label"
           ]

    assert custom("checks", %{
             "checks" => [
               %{"name" => "a", "kind" => "http", "url" => "https://u:p@x.test"},
               %{"name" => "b", "kind" => "tcp", "host" => "x"},
               %{"name" => "c", "kind" => "ping"},
               %{"name" => "d", "kind" => "dns", "host" => "x", "server" => "one.one"},
               %{
                 "name" => "e",
                 "kind" => "http",
                 "url" => "http://x",
                 "expect_status" => "400-200"
               }
             ]
           }) == [
             "checks.0.url",
             "checks.1.port",
             "checks.2.host",
             "checks.3.server",
             "checks.4.expect_status"
           ]

    assert custom("logs", %{
             "poll_interval" => "1ms",
             "files" => [
               %{"name" => "a", "paths" => ["/x"], "parse" => "regex", "include" => ["("]}
             ],
             "journald" => %{"matches" => ["--root=/"]}
           }) == ["files.0.include.0", "files.0.regex", "journald.matches.0", "poll_interval"]

    assert custom("otlp_local", %{"http" => "localhost", "enabled" => true}) == ["http"]
  end

  test "secrets: every string but labels resolves; values stay out of the config they are missing from" do
    config = %{
      "labels" => %{"password" => "vault:one"},
      "transport" => %{"otlp" => %{"headers" => %{"x" => "vault:one"}, "endpoint" => "https://o"}},
      "collectors" => %{
        "exec" => %{"commands" => [%{"name" => "c", "command" => ["x", "vault:two"]}]},
        "scrape" => %{
          "targets" => [%{"auth" => %{"bearer" => "vault:gone"}, "url" => "a vault:one"}]
        }
      }
    }

    {out, values} = Config.resolve_secrets(config, &%{"one" => "1", "two" => "2"}[&1])
    assert values == %{"one" => "1", "two" => "2", "gone" => nil}
    assert out["labels"] == config["labels"]
    assert out["transport"]["otlp"]["headers"] == %{"x" => "1"}
    assert [%{"command" => ["x", "2"]}] = out["collectors"]["exec"]["commands"]
    assert out["collectors"]["scrape"] == config["collectors"]["scrape"]

    assert Enum.sort(Config.secret_uses(config)) ==
             Enum.sort([
               {"https://o", "vault:one"},
               %{"command" => ["x", "vault:two"]},
               %{"auth" => %{"bearer" => "vault:gone"}, "url" => "a vault:one"}
             ])
  end
end

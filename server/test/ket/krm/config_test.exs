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

  # the agent's cases (`bad_targets_say_what_to_change` in packages/krm/src/config/runtimes.rs)
  test "runtime targets: the agent's rules" do
    good = [
      %{"name" => "api", "runtime" => "java", "match" => %{"exe" => "/usr/bin/java"}},
      %{"name" => "web", "runtime" => "php", "endpoint" => "unix:///run/php-fpm.sock"},
      %{
        "name" => "beam",
        "runtime" => "beam",
        "method" => "distribution",
        "options" => %{"node" => "app@web-1", "cookie" => "vault:beam"}
      },
      %{"name" => "misc", "runtime" => "other", "pid" => 12}
    ]

    check = &Config.check(Map.put(Config.defaults(), "runtimes", &1))
    assert check.(good) == []

    too_many = put_in(hd(good), ["options"], %{"ets_top" => 900})
    assert [%{path: "runtimes.0.options.ets_top"}] = check.([too_many])

    problems =
      check.([
        %{"name" => "a", "runtime" => "java"},
        %{
          "name" => "a",
          "runtime" => "node",
          "method" => "expvar",
          "pid" => 1,
          "match" => %{"exe" => "/(/"}
        },
        %{
          "name" => "b",
          "runtime" => "go",
          "method" => "expvar",
          "pid" => 1,
          "interval" => "10ms"
        },
        %{
          "name" => "c",
          "runtime" => "python",
          "method" => "py-spy",
          "pid" => 1,
          "endpoint" => "unix:///x"
        },
        %{
          "name" => "d",
          "runtime" => "beam",
          "options" => %{"node" => "app", "sampler_interval" => "5s"}
        },
        %{
          "name" => "e",
          "runtime" => "go",
          "endpoint" => "http://x",
          "auth" => %{"username" => "u", "bearer_token" => "vault:t"}
        }
      ])

    text = Enum.map_join(problems, "\n", &"#{&1.path}: #{&1.message}")

    for want <- [
          "runtimes.0: set match, pid or endpoint",
          "runtimes.1.name: another target is named \"a\"",
          "runtimes.1.method: expvar is not a method of node (use auto, process, prometheus, inspector)",
          "runtimes.1.match.exe: ",
          "runtimes.1.pid: set match or pid",
          "runtimes.2.endpoint: the expvar method needs",
          "runtimes.2.interval: ",
          "runtimes.3.options.py_spy_path: the py-spy method needs it",
          "runtimes.3.endpoint: must be an http(s) URL",
          "runtimes.4.options.node: must be name@host",
          "runtimes.4.options.sampler_interval",
          "runtimes.5.auth"
        ],
        do: assert(text =~ want)
  end

  test "secrets: no plain value in a target, references resolved wherever a credential goes" do
    target = %{
      "name" => "a",
      "runtime" => "go",
      "endpoint" => "http://u:hunter2@x/metrics?a=b@c",
      "auth" => %{"username" => "u", "password" => "hunter2"},
      "headers" => %{"x-key" => "k"}
    }

    assert [
             %{path: "runtimes.0.auth.password", message: msg},
             %{path: "runtimes.0.headers.x-key"},
             %{path: "runtimes.0.endpoint", message: url}
           ] =
             Config.check_partial(%{"runtimes" => [target]})

    assert msg =~ "vault:" and not String.contains?(msg, "hunter2")
    assert url =~ "auth" and not String.contains?(url, "hunter2")
    fine = %{"name" => "a", "runtime" => "go", "endpoint" => "http://x/metrics?a=b@c"}
    assert Config.check_partial(%{"runtimes" => [fine]}) == []

    config = %{
      "labels" => %{"password" => "vault:one"},
      "transport" => %{"otlp" => %{"headers" => %{"x-key" => "vault:one"}}},
      "runtimes" => [
        %{"auth" => %{"password" => "vault:two"}, "options" => %{"cookie" => "vault:missing"}}
      ]
    }

    {out, values} = Config.resolve_secrets(config, &%{"one" => "1", "two" => "2"}[&1])

    assert out == %{
             "labels" => %{"password" => "vault:one"},
             "transport" => %{"otlp" => %{"headers" => %{"x-key" => "1"}}},
             "runtimes" => [
               %{"auth" => %{"password" => "2"}, "options" => %{"cookie" => "vault:missing"}}
             ]
           }

    assert values == %{"one" => "1", "two" => "2", "missing" => nil}
  end

  test "secret_uses: what a target sends where, without what does not matter for it" do
    target = %{
      "name" => "a",
      "interval" => "5s",
      "endpoint" => "http://x",
      "auth" => %{"password" => "vault:two"}
    }

    config = %{
      "labels" => %{"a" => "vault:one"},
      "transport" => %{"otlp" => %{"headers" => %{"x" => "vault:one"}, "endpoint" => "https://o"}},
      "runtimes" => [target, %{"name" => "b", "pid" => 1}]
    }

    assert Enum.sort(Config.secret_uses(config)) ==
             Enum.sort([{"https://o", "vault:one"}, Map.drop(target, ["name", "interval"])])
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

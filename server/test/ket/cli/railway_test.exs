defmodule Ket.CLI.RailwayTest do
  # 27 §12.3 (#569): `ket railway node-name` picks this replica's address from fixtures (container addresses and
  # private DNS answers) and prints the exports bin/ket-entry evaluates.
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.CLI
  alias Ket.CLI.Railway
  alias Ket.Cluster.Railway, as: Strategy

  @secret String.duplicate("k", 64)
  @env %{
    "RAILWAY_ENVIRONMENT_ID" => "env-1",
    "RAILWAY_SERVICE_ID" => "svc-1",
    "RAILWAY_PRIVATE_DOMAIN" => "ket.railway.internal",
    "KET_SECRET_KEY_BASE" => @secret
  }
  @v4 {10, 250, 12, 7}
  @v6 {0xFD12, 0x3456, 0, 0, 0, 0, 0, 7}
  @docker {172, 17, 0, 2}

  # a DNS fixture: answers per record type, empty for the other
  defp dns(a, aaaa), do: fn "ket.railway.internal", t -> if t == :a, do: a, else: aaaa end

  defp exports(env, opts) do
    {:ok, lines} = Railway.node_name(env, Keyword.put_new(opts, :wait_ms, 0))

    Map.new(lines, fn "export " <> kv ->
      [k, v] = String.split(kv, "=", parts: 2)
      {k, v |> String.trim_leading("'") |> String.trim_trailing("'")}
    end)
  end

  test "new environment: the A record of this replica names the node; IPv4 distribution on 9100" do
    e = exports(@env, addrs: [@docker, @v6, @v4], resolve: dns([{10, 250, 12, 9}, @v4], [@v6]))

    assert e == %{
             "RELEASE_DISTRIBUTION" => "name",
             "RELEASE_NODE" => "ket@10.250.12.7",
             "ELIXIR_ERL_OPTIONS" =>
               "-kernel inet_dist_listen_min 9100 inet_dist_listen_max 9100",
             "RELEASE_COOKIE" => Strategy.cookie(@env, @secret)
           }
  end

  test "legacy environment: IPv6 only, inet6_tcp (inet6_tls when TLS distribution is asked for)" do
    e = exports(@env, addrs: [@v6], resolve: dns([], [@v6, {0xFD12, 0x3456, 0, 0, 0, 0, 0, 9}]))
    assert e["RELEASE_NODE"] == "ket@fd12:3456::7"

    assert e["ELIXIR_ERL_OPTIONS"] ==
             "-proto_dist inet6_tcp -kernel inet_dist_listen_min 9100 inet_dist_listen_max 9100"

    tls =
      Map.put(
        @env,
        "ELIXIR_ERL_OPTIONS",
        "-proto_dist inet_tls -ssl_dist_optfile /etc/ket/dist.conf"
      )

    e = exports(tls, addrs: [@v6], resolve: dns([], [@v6]))

    assert e["ELIXIR_ERL_OPTIONS"] =~
             ~r/^-proto_dist inet6_tls -ssl_dist_optfile \/etc\/ket\/dist.conf -kernel/
  end

  test "KET_DIST_PORT, client mode, KET_ERLANG_COOKIE and quoting" do
    env = Map.merge(@env, %{"KET_DIST_PORT" => "9200", "KET_ERLANG_COOKIE" => "own"})
    e = exports(env, addrs: [@v4], resolve: dns([@v4], []))
    assert e["ELIXIR_ERL_OPTIONS"] =~ "inet_dist_listen_min 9200 inet_dist_listen_max 9200"
    assert e["RELEASE_COOKIE"] == "own"

    # a remote shell or rpc next to the server leaves the port to it
    e = exports(env, addrs: [@v4], resolve: dns([@v4], []), client: true)
    assert e["ELIXIR_ERL_OPTIONS"] == ""

    {:ok, lines} =
      Railway.node_name(Map.put(@env, "ELIXIR_ERL_OPTIONS", "+S 2 -x it's"),
        addrs: [@v4],
        resolve: dns([@v4], []),
        wait_ms: 0,
        client: true
      )

    assert "export ELIXIR_ERL_OPTIONS='+S 2 -x it'\\''s'" in lines
  end

  test "DNS not caught up: retries until the deadline, then the first private address" do
    sleeps = :counters.new(1, [])
    sleep = fn _ -> :counters.add(sleeps, 1, 1) end

    e =
      exports(@env,
        addrs: [{203, 0, 113, 5}, @docker, @v6],
        resolve: dns([], []),
        wait_ms: 20,
        sleep: fn ms -> sleep.(ms) && Process.sleep(5) end
      )

    assert e["RELEASE_NODE"] == "ket@172.17.0.2"
    assert :counters.get(sleeps, 1) >= 1

    # an IPv6 private address when there is no IPv4 one
    assert exports(@env, addrs: [@v6], resolve: dns([], []))["RELEASE_NODE"] == "ket@fd12:3456::7"
    # an answer that shows up on a retry wins
    answers = :counters.new(1, [])

    late = fn _, t ->
      :counters.add(answers, 1, 1)
      if t == :a and :counters.get(answers, 1) > 2, do: [@v4], else: []
    end

    assert exports(@env,
             addrs: [@docker, @v4],
             resolve: late,
             wait_ms: 5_000,
             sleep: fn _ -> :ok end
           )[
             "RELEASE_NODE"
           ] == "ket@10.250.12.7"
  end

  test "dual stack: an AAAA answer before this replica's A record waits for the A" do
    answers = :counters.new(1, [])

    late_a = fn _, t ->
      :counters.add(answers, 1, 1)

      cond do
        t == :aaaa -> [@v6]
        :counters.get(answers, 1) > 2 -> [{10, 250, 12, 9}, @v4]
        true -> [{10, 250, 12, 9}]
      end
    end

    e = exports(@env, addrs: [@v6, @v4], resolve: late_a, wait_ms: 5_000, sleep: fn _ -> :ok end)
    assert e["RELEASE_NODE"] == "ket@10.250.12.7"
  end

  @tag :tmp_dir
  test "ket-entry: client commands (restart included) never get the server's fixed port", %{
    tmp_dir: dir
  } do
    File.cp!("rel/overlays/bin/ket-entry", Path.join(dir, "ket-entry"))
    # a stub release script: prints the distribution options it was started with
    File.write!(Path.join(dir, "ket"), "#!/bin/sh\necho \"opts=$ELIXIR_ERL_OPTIONS\"\n")
    File.chmod!(Path.join(dir, "ket"), 0o755)

    env = [
      {"KET_DIST_PORT", "9100"},
      {"RAILWAY_ENVIRONMENT_ID", nil},
      {"ELIXIR_ERL_OPTIONS", nil}
    ]

    run = fn cmd -> System.cmd("sh", [Path.join(dir, "ket-entry"), cmd], env: env) end

    for cmd <- ~w(restart stop rpc remote pid eval) do
      assert {out, 0} = run.(cmd)
      refute out =~ "inet_dist_listen_min", cmd
    end

    assert {out, 0} = run.("start")
    assert out =~ "inet_dist_listen_min 9100"
  end

  test "the command: exit 1 off Railway or without a private address, 2 on usage errors" do
    io = [tty: false, color: false]

    err =
      capture_io(:stderr, fn ->
        out =
          capture_io(fn ->
            off = Map.delete(@env, "RAILWAY_SERVICE_ID")
            assert CLI.run(["railway", "node-name"], io ++ [env: off]) == 1
            assert CLI.run(["railway", "nope"], io ++ [env: @env]) == 2
          end)

        assert out == ""
      end)

    assert err =~ "not on Railway"
    assert err =~ "usage: ket railway node-name"

    assert {:error, "no private address" <> _} =
             Railway.node_name(@env, addrs: [{203, 0, 113, 5}], resolve: dns([], []), wait_ms: 0)
  end
end

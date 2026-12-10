defmodule KetWeb.LiveMetricsTest do
  # #558 (26 §16.1): the live metric stream end to end over a real Bandit listener: join backfill frames, folded
  # points every step, monitor status frames, and the Op's checks. Shares the live registry of the node: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Keys, Live, Repo, Tenancy}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    Application.put_env(:ket, Live, tick_ms: 10)
    on_exit(fn -> Application.delete_env(:ket, Live) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    m = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: "viewer"})
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    {:ok, pat, _} =
      Keys.issue(%{kind: :pat, org_id: org.id, member_id: m.id, name: "p", expires_at: exp})

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{env: env.id, pat: pat, port: port}
  end

  defp sse(c, query, token) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    headers = if token, do: [{"authorization", "Bearer " <> token}], else: []
    path = "/api/v1/environments/#{c.env}/live/metrics?" <> URI.encode_query(query)
    {:ok, conn, _ref} = Mint.HTTP.request(conn, "GET", path, headers, nil)
    %{conn: conn, buf: "", status: nil, done: false}
  end

  defp next(s, timeout) do
    case String.split(s.buf, "\n\n", parts: 2) do
      [block, rest] ->
        {parse(block), %{s | buf: rest}}

      [_] when s.done ->
        {{:done, s.status, s.buf}, s}

      [_] ->
        {:ok, conn, responses} = Mint.HTTP.recv(s.conn, 0, timeout)

        responses
        |> Enum.reduce(%{s | conn: conn}, fn
          {:status, _, status}, s -> %{s | status: status}
          {:data, _, data}, s -> %{s | buf: s.buf <> data}
          {:done, _}, s -> %{s | done: true}
          _, s -> s
        end)
        |> next(timeout)
    end
  end

  defp parse(": ping"), do: :ping
  defp parse("retry: " <> _), do: :retry

  defp parse(block) do
    block
    |> String.split("\n")
    |> Map.new(fn line ->
      [k, v] = String.split(line, ": ", parts: 2)
      {k, if(k == "data", do: Jason.decode!(v), else: v)}
    end)
  end

  defp event!(s, name) do
    case next(s, 5_000) do
      {%{"event" => ^name, "data" => d}, s} -> {d, s}
      {:ping, s} -> event!(s, name)
      other -> flunk("expected #{name}, got #{inspect(elem(other, 0))}")
    end
  end

  defp subs(list), do: Jason.encode!(list)

  test "backfill on join, then the folded points every step", c do
    mid = <<System.unique_integer([:positive])::128>>
    monitor = Ket.ID.encode("krm", mid)

    query = %{
      "step_s" => "1",
      "window_s" => "60",
      "subs" =>
        subs([
          %{id: "load", source: "krm", metric: "system.cpu.load_average.1m", by: ["monitor"]},
          %{
            id: "peak",
            source: "krm",
            metric: "system.cpu.load_average.1m",
            by: ["monitor"],
            agg: "max"
          }
        ])
    }

    s = sse(c, query, c.pat)
    {:retry, s} = next(s, 5_000)
    {%{"id" => "load", "step_s" => 1, "series" => _}, s} = event!(s, "backfill")
    {%{"id" => "peak"}, s} = event!(s, "backfill")

    ts = System.os_time(:millisecond)

    sample = fn v ->
      {:krm_sample,
       %{metric: "system.cpu.load_average.1m", ts: ts, value: v, labels: %{}, monitor_id: mid}}
    end

    Live.publish(c.env, [sample.(1.0), sample.(3.0)])

    {%{"tiles" => tiles}, _s} = event!(s, "points")
    by = Map.new(tiles, &{&1["id"], &1["series"]})
    bucket = ts - rem(ts, 1000)
    assert [%{"labels" => %{"monitor" => ^monitor}, "points" => [[^bucket, 2.0]]}] = by["load"]
    assert [%{"points" => [[^bucket, 3.0]]}] = by["peak"]
  end

  test "a frame keeps at most 500 groups per bucket and drops partials past the horizon", c do
    query = %{
      "step_s" => "1",
      "window_s" => "60",
      "subs" =>
        subs([
          %{id: "load", source: "krm", metric: "system.cpu.load_average.1m", by: ["monitor"]}
        ])
    }

    s = sse(c, query, c.pat)
    {:retry, s} = next(s, 5_000)
    {%{"id" => "load"}, s} = event!(s, "backfill")

    ts = System.os_time(:millisecond)

    sample = fn i, at ->
      {:krm_sample,
       %{
         metric: "system.cpu.load_average.1m",
         ts: at,
         value: 1.0,
         labels: %{},
         monitor_id: <<i::128>>
       }}
    end

    # 501 nodes now, one 10 minutes late (older than the 60 s window)
    Live.publish(c.env, [sample.(0, ts - 600_000) | Enum.map(1..501, &sample.(&1, ts))])

    {%{"tiles" => [tile]}, _s} = event!(s, "points")
    bucket = ts - rem(ts, 1000)
    assert tile["truncated"] == true
    assert length(tile["series"]) == 500
    assert Enum.all?(tile["series"], &(&1["points"] == [[bucket, 1.0]]))
  end

  test "status frames for monitor state changes", c do
    s = sse(c, %{"status" => "true", "subs" => "[]"}, c.pat)
    {:retry, s} = next(s, 5_000)

    change = %{
      monitor_id: "krm_x",
      name: "web-1",
      env_id: c.env,
      from: "online",
      to: "offline",
      reason: nil
    }

    Phoenix.PubSub.broadcast(Ket.PubSub, "krm:env:" <> c.env, {:krm_status, change})

    {status, _} = event!(s, "status")

    assert status == %{
             "monitor_id" => "krm_x",
             "name" => "web-1",
             "from" => "online",
             "to" => "offline",
             "reason" => nil
           }
  end

  test "the Op's checks: credentials, subscriptions", c do
    {{:done, 401, _}, _} = next(sse(c, %{"subs" => "[]"}, nil), 5_000)

    bad = subs([%{id: "x", source: "krm", metric: "m", matchers: [["monitor", "=~", "web.*"]]}])
    {{:done, 400, body}, _} = next(sse(c, %{"subs" => bad}, c.pat), 5_000)
    assert Jason.decode!(body)["code"] == "invalid_input"

    twice = subs([%{id: "x", source: "krm", metric: "a"}, %{id: "x", source: "krm", metric: "b"}])
    {{:done, 400, _}, _} = next(sse(c, %{"subs" => twice}, c.pat), 5_000)

    # 6 h at 1 s would hold 21 600 points per series
    {{:done, 400, body}, _} =
      next(sse(c, %{"subs" => "[]", "step_s" => "1", "window_s" => "21600"}, c.pat), 5_000)

    assert Jason.decode!(body)["title"] =~ "at most 1000"
  end
end

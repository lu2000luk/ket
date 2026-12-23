defmodule Ket.Ops.ParityTest do
  # 08 §3.1, 01 §9.3 (R-3): nothing is dashboard-only or script-only. Every Op answers on REST (also checked by
  # KetWeb.OpsRouterTest through the listener), every bridge op is an Op or has a named Op twin, and every Op or
  # route the SPA calls exists.
  use ExUnit.Case, async: true

  alias Ket.Ops
  alias Ket.Scripts.Bridge.Catalog

  # bridge ops served by fast-path handlers, and the Op that offers the same feature on /api/v1
  @twins %{
    "config.get" => "config_vars.resolve",
    "user.kv.get" => "users.kv_get",
    "user.kv.cas" => "users.kv_set",
    "user.kv.incr" => "users.kv_incr",
    "users.get" => "users.get",
    "users.get_props" => "users.get",
    "users.set_props" => "users.set_properties",
    "users.event_count" => "users.event_counts",
    "users.in_cohort" => "cohorts.member_of",
    "events.trigger" => "events.capture",
    "appdb.query" => "connectors.query",
    "ext.call" => "elixir_hooks.test",
    "computed.get" => "computed.get",
    "computed.set" => "computed.set",
    "computed.delete" => "computed.delete",
    "ai.smart_decide" => "ai_decide.run",
    "flags.evaluate" => "flags.evaluate",
    "flags.override" => "flags.set_user_override",
    "flags.get_override" => "flags.list_user_overrides",
    "notify.send" => "integrations.notify",
    "offers.active" => "offers.list_active",
    "offers.grant" => "offers.grant",
    "offers.revoke" => "offers.revoke",
    "messages.send" => "messages.send",
    "krm_monitors.list" => "krm_monitors.list",
    # utils.ket (21 §10): the handler checks the capability of the peer and runs the Op
    "ket_peers.info" => "ket_peers.ops",
    "ket_peers.op" => "ket_peers.op",
    "ket_peers.sql" => "ket_peers.sql",
    # utils.railway (27 §18.1): the script reads Ket.Railway in its env; the Ops are the instance-level twins
    "railway.status" => "railway.status",
    "railway.replicas" => "railway_replicas.list",
    "railway_scale.get" => "railway_scale.get",
    "railway_scale.preview" => "railway_scale.preview",
    "railway_scale.apply" => "railway_scale.apply",
    # utils.cloudflare (28 §18.1): the script reads its own env
    "cloudflare.destinations" => "cloudflare_destinations.list",
    "cloudflare.workers" => "cloudflare_workers.list",
    "cloudflare.logpush_jobs" => "cloudflare_logpush.list",
    "cloudflare.set_worker_export" => "cloudflare_workers.enable"
  }

  # plumbing, not features (01 §9.3): an app has its own HTTP client, secrets are write-only from outside, the log
  # buffer and the scratchpad loader are the runtime's own (the scratchpad reads through each kind's read Op);
  # ai.complete and ai.inference run the AI proxy's own lifecycle, whose app API is the proxy endpoints (04 §2.1)
  @plumbing ~w(net.fetch secrets.get log.flush scratchpad.load ai.complete ai.inference)

  # the KetWeb.Session and KetWeb.OAuth consent routes the SPA may call besides Ops (`api.request`)
  @session_routes [
    {"GET", "/me"},
    {"PATCH", "/me"},
    {"GET", "/instance"},
    {"GET", "/me/sessions"},
    {"DELETE", "/me/sessions/:id"},
    {"POST", "/me/password"},
    # 08 §3 2FA and SSO: the signed-in human's own session state, never a key's
    {"POST", "/me/2fa/setup"},
    {"POST", "/me/2fa/enable"},
    {"POST", "/me/2fa/disable"},
    {"POST", "/me/2fa/recovery-codes"},
    {"POST", "/session/sso/discover"},
    {"POST", "/session"},
    {"DELETE", "/session"},
    {"POST", "/session/reauth"},
    {"GET", "/oauth/consent"},
    {"POST", "/oauth/decision"}
  ]

  @web Path.expand("../../../../apps/web/src", __DIR__)

  test "every Op is exposed on REST with a route" do
    for op <- Ops.all() do
      assert :rest in op.exposure, op.name
      {method, path} = op.http
      segments = path |> String.split("/", trim: true) |> Enum.map(&String.replace(&1, ":", "x"))
      m = method |> Atom.to_string() |> String.upcase()
      assert {:ok, _name, _params} = KetWeb.OpsRouter.match(m, segments), op.name
    end
  end

  test "every bridge op is an Op, has an Op twin, or is named plumbing" do
    for name <- Catalog.names() do
      {:ok, {_cap, handler}} = Catalog.fetch(name)

      case handler do
        {:op, op} ->
          assert {:ok, _} = Ops.fetch(op), "bridge op #{name} runs unregistered Op #{op}"

        {:op, op, _perm} ->
          assert {:ok, _} = Ops.fetch(op), "bridge op #{name} runs unregistered Op #{op}"

        {:unavailable, _what} ->
          :ok

        _fast_path ->
          twin = Map.get(@twins, name)

          assert twin || name in @plumbing,
                 "bridge op #{name} has no REST twin: add an Op and list it in @twins"

          if twin, do: assert({:ok, _} = Ops.fetch(twin), "#{name}: twin #{twin} is not an Op")
      end
    end

    # a stale entry here would hide a removed or renamed bridge op
    assert Map.keys(@twins) -- Catalog.names() == []
    assert @plumbing -- Catalog.names() == []
  end

  test "every Op the dashboard calls is registered" do
    calls = web_sources() |> Enum.flat_map(&op_calls/1) |> Enum.uniq()
    # the scan must see the SPA's calls, or this test checks nothing
    assert length(calls) > 50

    for name <- calls, do: assert({:ok, _} = Ops.fetch(name), "the SPA calls unknown Op #{name}")
  end

  test "the dashboard calls no route besides the Ops and the session routes" do
    for {method, path} <- web_sources() |> Enum.flat_map(&requests/1) |> Enum.uniq() do
      assert {method, path} in @session_routes,
             "the SPA calls #{method} #{path}, which is not an Op: add an Op instead"
    end
  end

  defp web_sources do
    assert File.dir?(@web), "apps/web/src not found at #{@web}"

    for f <- Path.wildcard(Path.join(@web, "**/*.{ts,tsx}")),
        not String.contains?(f, ".test."),
        do: File.read!(f)
  end

  # `api.op("flags.list"`, `useOpQuery<T>(\n "flags.list"`, `opQuery(api, "flags.get"`, `useOpMutation("x.y"`
  # (no `=` in between, so `p.op === X ? t("a.b")` is not read as a call)
  @op_call ~r/(?:\.op|useOpQuery|useOpMutation|opQuery|opInfiniteQuery)\b[^"();=]{0,300}?\(\s*(?:[a-z]+,\s*)?"([a-z_]+\.[a-z_]+)"/s

  defp op_calls(text),
    do: for([_, name] <- Regex.scan(@op_call, text), do: name)

  # `api.request<T>("GET", "/me"` or a template literal with one interpolated id; the query string is dropped
  @request ~r/\.request\b[^"();]{0,200}?\(\s*"([A-Z]+)",\s*["`]([^"`?]+)/s

  defp requests(text) do
    for [_, method, path] <- Regex.scan(@request, text),
        do: {method, Regex.replace(~r/\$\{[^}]+\}/, path, ":id")}
  end
end

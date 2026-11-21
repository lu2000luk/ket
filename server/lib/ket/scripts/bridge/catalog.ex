defmodule Ket.Scripts.Bridge.Catalog do
  @moduledoc """
  The ops catalog (03 §5.4): op name -> `{capability, handler}`. Adding an op is one line.

    * capability: `nil` (always) or the permission the invocation's `capabilities` must cover
      (`Ket.Authz.covers?/2`, so `kv:write` covers `kv:read`)
    * handler: `{module, fun}` called as `module.fun(call, args)` (`call` = the invocation's context plus `inv`,
      `deadline_mono_ms`, `request_id`; `args` = the decoded JSON object) returning `{:ok, data}` or
      `{:error, %Ket.Error{}}`; `{:op, "name"}` runs the registered Op `name` as the invocation's script actor
      (`Ket.Ops.run/4`, the Op's scope id is forced to the invocation's, 03 §16); `{:unavailable, what}` answers
      `unavailable` ("not available yet: what").

  `invocation.complete` and the bundle route are host-only plumbing (the router serves them), not in this table.
  `config :ket, :bridge_ops, %{...}` adds entries (tests; plugins).
  """
  alias Ket.Scripts.Bridge.Handlers, as: H

  @catalog %{
    "config.get" => {nil, {:unavailable, "config vars, #53"}},
    "user.kv.get" => {"kv:read", {:unavailable, "the user store (Ket.UserKV), #28"}},
    "user.kv.cas" => {"kv:write", {:unavailable, "the user store (Ket.UserKV), #28"}},
    "user.kv.incr" => {"kv:write", {:unavailable, "the user store (Ket.UserKV), #28"}},
    "users.get" => {"users:read", {H, :users_get}},
    "users.get_props" => {"users:read", {H, :users_get_props}},
    "users.set_props" => {"users:write", {:unavailable, "user property ingest, #27"}},
    "users.event_count" => {"users:read", {H, :users_event_count}},
    "users.in_cohort" => {"users:read", {:unavailable, "cohorts, #31"}},
    "events.trigger" => {"events:write", {:unavailable, "server-side ingest append, #23"}},
    "appdb.query" => {"connectors:read", {:unavailable, "connectors, #55"}},
    "net.fetch" => {nil, {:unavailable, "egress, #48"}},
    "ext.call" => {nil, {:unavailable, "Elixir hook modules, #60"}},
    "computed.get" => {"computed:read", {:unavailable, "computed values, #29"}},
    "computed.set" => {"computed:write", {:unavailable, "computed values, #29"}},
    "computed.delete" => {"computed:write", {:unavailable, "computed values, #29"}},
    "jobs.enqueue" => {"jobs:write", {:unavailable, "script jobs, #61"}},
    "ai.smart_decide" => {"ai:read", {:unavailable, "smartDecide, #76"}},
    "ai.complete" => {"ai:write", {:unavailable, "the AI proxy, #73"}},
    "secrets.get" => {nil, {:unavailable, "secrets, #53"}},
    "flags.evaluate" => {"flags:read", {:unavailable, "flag evaluation, #63"}},
    "flags.override" => {"flags:write", {:unavailable, "per-user flag overrides, #66"}},
    "flags.set_state" => {"flags:write", {:unavailable, "toggling flags from scripts, #67"}},
    "offers.active" => {"offers:read", {:unavailable, "offers, #119"}},
    "offers.grant" => {"offers:write", {:unavailable, "offers, #119"}},
    "offers.revoke" => {"offers:write", {:unavailable, "offers, #119"}},
    "journeys.enroll" => {"messaging:write", {:unavailable, "journeys, #117"}},
    "log.flush" => {nil, {H, :log_flush}}
  }

  @spec fetch(String.t()) :: {:ok, {String.t() | nil, term()}} | :error
  def fetch(op) do
    case Map.fetch(@catalog, op) do
      :error -> Map.fetch(Application.get_env(:ket, :bridge_ops, %{}), op)
      found -> found
    end
  end

  @doc "Every op name served by this table."
  def names, do: Map.keys(@catalog)
end

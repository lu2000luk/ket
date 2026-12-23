defmodule Ket.Scripts.Bridge.TestMode do
  @moduledoc false
  # The bridge of a `scripts.test` invocation (03 §14.4): its context carries `test: %{mode, mocks, sink}`.
  #
  #   * write ops never run: each answers a plausible success and is sent to `sink` as a "would-do" effect
  #     (`{:ket_would_do, inv, entry}`): `kv.set {key, from, to}`, `kv.incr {key, from, to}`, `net.fetch {method, url
  #     (secrets masked), body_preview}`, `events.trigger {name, props}`, any other `{op, args}`;
  #   * `mode: :mock`: reads answer from `mocks` (`kv` key => value, `connectors` name => rows, `fetch` [{url
  #     (prefix), method?, status?, headers?, body?}], `ops` op => data); an unmocked read is `unavailable`, except
  #     `config.get` (the script's own config, loaded for every ctx), which reads the real one unless mocked;
  #   * `mode: :live_read`: reads hit real data (the capability checks still apply); `fetch` mocks still answer;
  #     connectors run read-only whatever the grant (`Grants.connector/2`), and `ext.call` (a loaded Elixir function
  #     that may write anything) is a would-do in both modes, answering `mocks.ops["ext.call"]` or `{}`;
  #   * `ket_peers.op` (another Ket instance): an Op that is not a read is a would-do too; mocks are
  #     `mocks.ops["ket_peers.op:<peer>:<op>"]`, else `mocks.ops["ket_peers.op"]` (`Ket.Peering.Script`);
  #   * `secrets.get` answers from `mocks.secrets` (name => value) in both modes, never from the vault.
  #
  # Capability, allowlist and quota checks ran before this, exactly as for a deployed invocation.
  alias Ket.Scripts.Bridge.Handlers
  alias Ket.Scripts.Observe.Redact

  @writes ~w(user.kv.cas user.kv.incr users.set_props events.trigger computed.set computed.delete flags.override
    flags.set_state net.fetch jobs.enqueue ai.complete ai.inference offers.grant offers.revoke journeys.enroll
    messages.send ext.call)
  @preview 256

  def writes, do: @writes

  def run(_test, _call, "log.flush", _args, _real), do: {:ok, %{}}

  def run(test, call, op, args, _real) when op in @writes do
    {entry, data} = would_do(test, call, op, args)
    send(test.sink, {:ket_would_do, call.inv, entry})
    {:ok, data}
  end

  # only its handler knows whether the peer's Op writes
  def run(_test, _call, "ket_peers.op", _args, real), do: real.()

  # the vault never answers a test, live_read included: the value would reach a scripts:write caller (03 §11)
  def run(test, _call, "secrets.get", args, _real), do: mock(test.mocks, "secrets.get", args)

  # the script's own config is not data: the runtime loads it for every ctx, so a mock run reads it unless
  # `mocks.ops["config.get"]` overrides it (07 §5.9 `config` override)
  def run(%{mode: :mock} = test, _call, "config.get", args, real) do
    if is_map(test.mocks["ops"]) and Map.has_key?(test.mocks["ops"], "config.get"),
      do: mock(test.mocks, "config.get", args),
      else: real.()
  end

  def run(%{mode: :mock} = test, _call, op, args, _real), do: mock(test.mocks, op, args)
  def run(_test, _call, _op, _args, real), do: real.()

  # --- would-do ---------------------------------------------------------------------------------------------------

  defp would_do(test, call, "user.kv.cas", args) do
    {from, ver} = current(test, call, args)
    to = args["value"]
    op = if to == nil, do: "kv.delete", else: "kv.set"
    {%{op: op, key: args["key"], from: from, to: to}, %{ok: true, ver: (ver || 0) + 1}}
  end

  defp would_do(test, call, "user.kv.incr", args) do
    {from, ver} = current(test, call, args)
    by = if is_number(args["by"]), do: args["by"], else: 1
    to = if(is_number(from), do: from, else: 0) + by
    {%{op: "kv.incr", key: args["key"], from: from, to: to}, %{value: to, ver: (ver || 0) + 1}}
  end

  defp would_do(_test, _call, "events.trigger", args) do
    id = "evt_" <> Base.encode16(Ket.ID.uuid7(), case: :lower)
    {%{op: "events.trigger", name: args["name"], props: args["props"] || %{}}, %{id: id}}
  end

  defp would_do(test, _call, "net.fetch", args) do
    method = args |> Map.get("method", "GET") |> to_string() |> String.upcase()
    url = to_string(args["url_ref"] || "")

    entry = %{
      op: "net.fetch",
      method: method,
      url: Redact.scrub(url),
      body_preview: preview(args["body_b64"])
    }

    {entry, fetch_mock(test.mocks, method, url)}
  end

  defp would_do(_test, _call, "computed.set", args),
    do: {%{op: "computed.set", key: args["key"], to: args["value"]}, %{version: 1}}

  defp would_do(_test, _call, "computed.delete", args),
    do: {%{op: "computed.delete", key: args["key"]}, %{deleted: true}}

  # a plausible queued delivery, unless `mocks.ops["messages.send"]` answers
  defp would_do(%{mocks: %{"ops" => %{"messages.send" => d}}}, _call, "messages.send", args),
    do: {%{op: "messages.send", args: args}, d}

  defp would_do(_test, _call, "messages.send", args),
    do:
      {%{op: "messages.send", args: args},
       %{delivery_id: "dlv_test", status: "queued", reason: nil, replayed: false}}

  defp would_do(test, _call, op, args) do
    data =
      case test.mocks["ops"] do
        %{^op => d} -> d
        _ -> %{}
      end

    {%{op: op, args: args}, data}
  end

  # the key's current value: the kv mock, or (live_read) the stored one
  defp current(%{mode: :mock, mocks: mocks}, _call, args) do
    case mocks["kv"] do
      %{} = kv -> if Map.has_key?(kv, args["key"]), do: {kv[args["key"]], 1}, else: {nil, nil}
      _ -> {nil, nil}
    end
  end

  defp current(_test, call, args) do
    case Handlers.user_kv_get(call, %{"user" => args["user"], "keys" => [args["key"]]}) do
      {:ok, %{values: %{} = values}} ->
        case Map.fetch(values, args["key"]) do
          {:ok, %{v: v, ver: ver}} -> {v, ver}
          :error -> {nil, nil}
        end

      _ ->
        {nil, nil}
    end
  rescue
    _ -> {nil, nil}
  end

  defp preview(nil), do: nil

  defp preview(b64) do
    case Base.decode64(b64) do
      {:ok, body} ->
        body = binary_part(body, 0, min(byte_size(body), @preview))
        if String.valid?(body), do: Redact.scrub(body), else: "<#{byte_size(body)} bytes binary>"

      :error ->
        nil
    end
  end

  # --- mocks ------------------------------------------------------------------------------------------------------

  defp fetch_mock(mocks, method, url) do
    case Enum.find(List.wrap(mocks["fetch"]), &fetch_match?(&1, method, url)) do
      nil ->
        %{status: 200, headers: %{}, body_b64: ""}

      m ->
        %{status: status(m["status"]), headers: headers(m["headers"]), body_b64: body(m["body"])}
    end
  end

  defp fetch_match?(%{"url" => prefix} = m, method, url) when is_binary(prefix),
    do:
      String.starts_with?(url, prefix) and
        (m["method"] == nil or String.upcase(to_string(m["method"])) == method)

  defp fetch_match?(_m, _method, _url), do: false

  defp status(s) when is_integer(s), do: s
  defp status(_), do: 200
  defp headers(h) when is_map(h), do: h
  defp headers(_), do: %{}
  defp body(nil), do: ""
  defp body(b) when is_binary(b), do: Base.encode64(b)
  defp body(b), do: Base.encode64(Jason.encode!(b))

  defp mock(mocks, "user.kv.get", args) do
    kv = if is_map(mocks["kv"]), do: mocks["kv"], else: %{}

    values =
      for k <- List.wrap(args["keys"]),
          Map.has_key?(kv, k),
          into: %{},
          do: {k, %{v: kv[k], ver: 1}}

    {:ok, %{values: values}}
  end

  defp mock(mocks, "appdb.query", args) do
    name = args["connector"] || args["name"]

    case mocks["connectors"] do
      %{^name => rows} when is_list(rows) -> {:ok, %{rows: rows}}
      _ -> unmocked("appdb.query (connector #{inspect(name)})")
    end
  end

  defp mock(mocks, "secrets.get", %{"name" => name}) do
    case mocks["secrets"] do
      %{^name => v} when is_binary(v) ->
        {:ok, %{value: v}}

      _ ->
        {:error, :unavailable,
         "no mock for secrets.get (#{inspect(name)}): add it to mocks.secrets (a test never reads the vault)",
         nil}
    end
  end

  defp mock(mocks, op, _args) do
    case mocks["ops"] do
      %{^op => data} -> {:ok, data}
      _ -> unmocked(op)
    end
  end

  defp unmocked(what),
    do:
      {:error, :unavailable,
       "no mock for #{what}: add it to mocks or test with bridge: live_read", nil}
end

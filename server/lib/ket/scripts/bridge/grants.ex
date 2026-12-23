defmodule Ket.Scripts.Bridge.Grants do
  @moduledoc """
  Fine-grained capability grants, checked on every bridge call (03 §9.4): "bridge op bits and fine-grained grants
  come from `granted_caps` ∩ the hook variant's allowlist". The catalog's coarse permission (`events:write`,
  `connectors:read`, `flags:write`, `ai:write`, ...) is checked first from the invocation's `capabilities`; when the
  context also carries `grants` (the deployment's approved manifest, `script_deployments.granted_caps`, the
  `Ket.Capabilities` shape of 03 §7) this narrows it:

    * `events.trigger`: the event name is in `events` (a list), or `events: "*"`;
    * `appdb.query`: the connector has an entry in `connectors` (`connector/2`: `"write"` runs with write access
      where that env's config allows it, `"read"` reads);
    * `ket_peers.*`: the peer has an entry in `ketPeers` (`peer/2`: `"write"` also runs Ops that are not reads);
    * `flags.set_state`, the rollout plan writes (`flags.set_rollout_plan`, `flags.pause_rollout`,
      `flags.resume_rollout`, `flags.cancel_rollout`, `flags.advance_rollout`, `flags.check_rollout_guards`) and
      the scheduled change writes (`flags.schedule_change`, `flags.update_scheduled_change`,
      `flags.cancel_scheduled_change`): `flags: "write"` (`"override"` allows `flags.override` only);
    * `flags.override`: `flags: "override" | "write"`;
    * `ai.smart_decide`: `"decide"` in `ai`; `ai.complete`: `"complete"` in `ai`; `ai.prompts.get`: `"prompts"`
      in `ai`;
    * `jobs.enqueue`: `jobs: true`; `offers.grant` / `offers.revoke`: `offers: true`; `journeys.enroll`:
      `journeys: true`; `messages.send`: `messaging: true`.

  `capabilities("all")` (`%{"all" => true}`, R-26) passes every one of these checks, and `connector/2` gives it
  write access on every connector; the hook variant's allowlist (checked separately in
  `Ket.Scripts.Bridge.Dispatch`) and the `scripts.test` / read-only scratch downgrade still apply.

  Every other op is decided by the coarse permission alone. A context without `grants` (contract tests, an Elixir
  hook, a replay with explicit capabilities) gets only the coarse check, and `connector/2` falls back to the
  capability strings `appdb:<name>:read|write` / `connectors:read|write` (03 §12.5).
  """
  alias Ket.Error
  alias Ket.Scripts.Capabilities

  @flag_writes ~w(flags.set_state flags.set_rollout_plan flags.pause_rollout flags.resume_rollout
                  flags.cancel_rollout flags.advance_rollout flags.check_rollout_guards
                  flags.schedule_change flags.update_scheduled_change flags.cancel_scheduled_change)

  @doc "`:ok`, or the bridge error that refuses `op` for `call` (`forbidden_capability`, `details.capability`)."
  def check(call, op, args) do
    case call[:grants] do
      g when is_map(g) -> if Capabilities.all?(g), do: :ok, else: narrow(g, op, args)
      _ -> :ok
    end
  end

  defp narrow(g, "events.trigger", %{"name" => name}) when is_binary(name) do
    case get(g, "events") do
      "*" -> :ok
      names when is_list(names) -> if name in names, do: :ok, else: deny("events: #{name}")
      _ -> deny("events: #{name}")
    end
  end

  defp narrow(g, op, _) when op in @flag_writes, do: level(g, "flags", ["write"], "flags: write")

  defp narrow(g, "flags.override", _),
    do: level(g, "flags", ["override", "write"], "flags: override")

  defp narrow(g, "ai.smart_decide", _), do: member(g, "ai", "decide")
  defp narrow(g, "ai.complete", _), do: member(g, "ai", "complete")
  defp narrow(g, "ai.inference", _), do: member(g, "ai", "complete")
  defp narrow(g, "ai.prompts.get", _), do: member(g, "ai", "prompts")
  defp narrow(g, "jobs.enqueue", _), do: flag(g, "jobs")
  defp narrow(g, "offers.grant", _), do: flag(g, "offers")
  defp narrow(g, "offers.revoke", _), do: flag(g, "offers")
  defp narrow(g, "journeys.enroll", _), do: flag(g, "journeys")
  defp narrow(g, "messages.send", _), do: flag(g, "messaging")
  defp narrow(_g, _op, _args), do: :ok

  @doc """
  The access the invocation has on connector `name`: `{:ok, :prefer_write | :read}` or `forbidden`. From `grants`
  (`connectors: {name: "read" | "write"}`) when the context has them, else from the capability list; always
  `:read` in a `scripts.test` invocation.
  """
  def connector(call, name) do
    access =
      case call[:grants] do
        g when is_map(g) -> granted_connector(connector_level(g, name), name)
        _ -> listed_connector(call[:capabilities] || [], name)
      end

    # scripts.test (03 §14.4): a test or replay never writes to a customer DB, whatever the grant; nor does a
    # read-only scratch run (03 §22) or a hook with deps (03 §6.4)
    if access == {:ok, :prefer_write} and
         (is_map(call[:test]) or get_in(call, [:scratch, :read_only]) == true or
            call[:cached] == true),
       do: {:ok, :read},
       else: access
  end

  defp connector_level(g, name),
    do: if(Capabilities.all?(g), do: "write", else: get(get(g, "connectors") || %{}, name))

  defp granted_connector("write", _name), do: {:ok, :prefer_write}
  defp granted_connector("read", _name), do: {:ok, :read}
  defp granted_connector(_, name), do: no_connector(name)

  defp listed_connector(caps, name) do
    has? = fn needed -> Enum.any?(caps, &Ket.Authz.covers?(&1, needed)) end

    cond do
      has?.("connectors:write") or "appdb:#{name}:write" in caps -> {:ok, :prefer_write}
      has?.("connectors:read") or "appdb:#{name}:read" in caps -> {:ok, :read}
      true -> no_connector(name)
    end
  end

  defp no_connector(name),
    do:
      {:error,
       Error.new(:forbidden, "this invocation has no grant on connector #{name}", %{
         capability: "connectors.#{name}"
       })}

  defp level(g, key, ok, label), do: if(get(g, key) in ok, do: :ok, else: deny(label))

  defp member(g, key, item) do
    if item in List.wrap(get(g, key)), do: :ok, else: deny("#{key}: #{item}")
  end

  defp flag(g, key), do: if(get(g, key) == true, do: :ok, else: deny("#{key}: true"))

  @doc """
  The access the invocation has on the Ket peer `name` (21 §10): `{:ok, :write | :read}` or `forbidden`. From
  `grants` (`ketPeers: {name: "read" | "write"}`) when the context has them, else from the capability list. What a
  test, a read-only scratch run or a cached hook may not write is `Ket.Peering.Script`'s to say.
  """
  def peer(call, name) do
    case peer_level(call, name) do
      "write" ->
        {:ok, :write}

      "read" ->
        {:ok, :read}

      _ ->
        {:error,
         Error.new(
           :forbidden,
           "this deployment was not granted the Ket peer #{name}: declare capabilities({ ketPeers: { \"#{name}\": \"read\" } }) and deploy again",
           %{capability: "ketPeers.#{name}"}
         )}
    end
  end

  defp peer_level(%{grants: g}, name) when is_map(g),
    do: if(Capabilities.all?(g), do: "write", else: get(get(g, "ketPeers") || %{}, name))

  defp peer_level(call, _name) do
    has? = fn needed ->
      Enum.any?(call[:capabilities] || [], &Ket.Authz.covers?(&1, needed))
    end

    cond do
      has?.("ket_peers:write") -> "write"
      has?.("ket_peers:read") -> "read"
      true -> nil
    end
  end

  # stored manifests have string keys; one built in code may use atoms
  defp get(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, v} ->
        v

      :error ->
        Enum.find_value(map, &atom_key(&1, key))
    end
  end

  defp get(_, _), do: nil

  defp atom_key({k, v}, key) when is_atom(k), do: if(Atom.to_string(k) == key, do: v)
  defp atom_key(_, _key), do: nil

  defp deny(cap),
    do:
      {:error, :forbidden_capability, "this deployment was not granted #{cap}",
       %{capability: cap}}
end

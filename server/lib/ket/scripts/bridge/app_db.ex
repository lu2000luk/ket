defmodule Ket.Scripts.Bridge.AppDb do
  @moduledoc """
  The `appdb.query` bridge op (03 §5.4 #8, §12.5): `{connector, kind_op, payload, timeout_ms?, max_rows?,
  cache_ttl_ms?}` -> the kind's result, run by `Ket.Connectors.query/5` in the invocation's environment within its
  deadline.

  Grants (the invocation's capabilities): `appdb:<name>:read` / `appdb:<name>:write` for one connector,
  `connectors:read` / `connectors:write` for all of the project's. A write grant runs with write access only where
  the connector's config in this environment is `read_write`; elsewhere the script reads (so a staging write grant
  does not matter in a read-only production). No grant -> `forbidden_capability`.

  shortcut: grants are read from the invocation's capability list until deploy-time grants (#53) write
  `granted_caps`; the per-connector strings are what `capabilities({connectors: {main: "read"}})` maps to.
  """
  alias Ket.{Connectors, Error}

  def query(call, %{"connector" => ref, "kind_op" => op} = args)
      when is_binary(ref) and is_binary(op) do
    target = %{org_id: call.org_id, project_id: call.project_id, env_id: call.env_id}

    with {:ok, payload} <- payload(args["payload"]),
         {:ok, c} <- Connectors.get(target, ref),
         {:ok, access} <- grant(call.capabilities, c.name) do
      Connectors.query(target, c, op, payload,
        access: access,
        timeout_ms: int(args["timeout_ms"]),
        max_rows: int(args["max_rows"]),
        cache_ttl_ms: int(args["cache_ttl_ms"]),
        deadline_mono_ms: call.deadline_mono_ms
      )
    end
  end

  def query(_call, _args),
    do: {:error, Error.new(:invalid_input, "appdb.query needs connector and kind_op")}

  defp payload(nil), do: {:ok, %{}}
  defp payload(%{} = p), do: {:ok, p}
  defp payload(_), do: {:error, Error.new(:invalid_input, "payload must be an object")}

  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil

  @doc "The access the capability list grants on connector `name`: `{:ok, :prefer_write | :read}` or forbidden."
  def grant(caps, name) do
    has? = fn needed -> Enum.any?(caps, &Ket.Authz.covers?(&1, needed)) end

    cond do
      has?.("connectors:write") or "appdb:#{name}:write" in caps -> {:ok, :prefer_write}
      has?.("connectors:read") or "appdb:#{name}:read" in caps -> {:ok, :read}
      true -> {:error, Error.new(:forbidden, "this invocation has no grant on connector #{name}")}
    end
  end
end

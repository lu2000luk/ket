defmodule Ket.Cloudflare.Valkey do
  @moduledoc """
  The request dedupe marks shared by every edge node (28 §5.3) when `KET_VALKEY_URL` is set. Best effort with a 50 ms
  timeout: without an answer the node's own marks (`Ket.Ingest.Dedup`) decide.
  """

  @name __MODULE__
  @timeout_ms 50

  @doc "The Valkey URL (`KET_VALKEY_URL`, or `config :ket, Ket.Cloudflare, valkey_url:`), nil when unset."
  @spec url() :: String.t() | nil
  def url,
    do:
      Application.get_env(:ket, Ket.Cloudflare, [])[:valkey_url] ||
        Application.get_env(:ket, :boot, [])[:valkey_url]

  @doc false
  def child_spec(_) do
    uri =
      case url() do
        "valkey://" <> rest -> "redis://" <> rest
        "valkeys://" <> rest -> "rediss://" <> rest
        u -> u
      end

    Supervisor.child_spec({Redix, {uri, [name: @name, sync_connect: false]}}, id: __MODULE__)
  end

  @doc "Whether another node marked `key`."
  @spec seen?(String.t()) :: boolean()
  def seen?(key), do: command(["EXISTS", key]) == {:ok, 1}

  @doc "Marks `key` for `ttl_ms`."
  @spec put(String.t(), pos_integer()) :: :ok
  def put(key, ttl_ms) do
    command(["SET", key, "1", "PX", ttl_ms])
    :ok
  end

  defp command(cmd) do
    if Process.whereis(@name), do: Redix.command(@name, cmd, timeout: @timeout_ms), else: :off
  catch
    :exit, _ -> :off
  end
end

defmodule Ket.Peering.Kind do
  @moduledoc """
  Integration kind `ket` (21 §8): another Ket instance, by its URL and a share key (`ket_shr_`, pasted, or received
  by `ket_peers.pair`). Capability `ket_peer`: the instance's shared data and Ops.

  `test/2` says hello; `health/2` repeats the handshake every `KET_PEERING_HANDSHAKE_S` and on every check after a
  failure (`degraded` while the remote sends kinds this Ket cannot read yet).
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Peering.{Client, Peers}

  @impl true
  def meta,
    do: %{
      title: "Ket",
      category: :observability,
      description: "Another Ket instance that shares data and Ops with this one.",
      docs: "guides/ket-to-ket.md"
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "url" => %{
          "type" => "string",
          "title" => "URL",
          "maxLength" => 500,
          "description" => "https://ket.example.com"
        },
        "share_key" => %{
          "type" => "string",
          "title" => "Share key",
          "writeOnly" => true,
          "maxLength" => 512,
          "description" => "ket_shr_… from the other instance"
        }
      },
      "required" => ["url", "share_key"]
    }

  @impl true
  def capabilities, do: ~w(ket_peer)

  @impl true
  def validate(config, _credentials) do
    case Client.base_url(config["url"]) do
      {:ok, _} -> :ok
      {:error, msg} -> {:error, "url " <> msg}
    end
  end

  @impl true
  def test(install, _opts) do
    case Peers.hello(install) do
      {:ok, hello} ->
        {:ok, Map.take(hello, ~w(instance_id name ket_version peering_protocol share))}

      {:error, e} ->
        {:error, e.message}
    end
  end

  @impl true
  def health(install, _opts) do
    peer = Peers.get(install.id)

    if Peers.due?(peer) do
      case install |> Peers.fetch() |> Peers.store() do
        {:ok, %{kinds_unsupported: []}} -> :ok
        {:ok, peer} -> {:degraded, unsupported(peer)}
        {:error, e} -> {:error, e.message}
      end
    else
      if peer.kinds_unsupported == [], do: :ok, else: {:degraded, unsupported(peer)}
    end
  end

  defp unsupported(peer),
    do:
      "the other Ket is newer: upgrade this one to read #{Enum.join(peer.kinds_unsupported, ", ")}"
end

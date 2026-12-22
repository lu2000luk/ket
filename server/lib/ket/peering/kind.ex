defmodule Ket.Peering.Kind do
  @moduledoc """
  Integration kind `ket` (21 §8): another Ket instance, by its URL and a share key (`ket_shr_`, pasted, or received
  by `ket_peers.pair`). Capabilities: `ket_peer`, the instance's shared data and Ops; `otel_federated`, a source of
  `obs.query` (`Ket.Peering.Federated`); `telemetry_sink`, a destination of the forward rules (`forward/3`, 21 §9.4).
  Its import runs copy what `sync` maps (`Ket.Peering.Sync`).

  `test/2` says hello; `health/2` repeats the handshake every `KET_PEERING_HANDSHAKE_S` and on every check after a
  failure (`degraded` while the remote sends kinds this Ket cannot read yet).
  """
  @behaviour Ket.Integrations.Kind

  alias Ket.Error
  alias Ket.Peering.{Client, Export, Instance, Peers, Remote, Sync}

  # the peer's edge takes 1000 events and 1 MiB per request (02 §5)
  @max_events 1000
  @max_event_bytes 900_000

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
        },
        "sync" => %{
          "type" => "array",
          "title" => "Copy data here",
          "description" =>
            "Environments of the other instance whose data is copied into one here",
          "maxItems" => 50,
          "items" => %{
            "type" => "object",
            "properties" => %{
              "remote_env" => %{
                "type" => "string",
                "minLength" => 1,
                "maxLength" => 200,
                "title" => "From",
                "description" => "its id, slug or project/environment"
              },
              "env_id" => %{
                "type" => "string",
                "pattern" => "^env_[0-9a-z]{26}$",
                "title" => "Into",
                "description" => "default: the integration's environment"
              },
              "kinds" => %{
                "type" => "array",
                "items" => %{"type" => "string", "enum" => Export.kinds()},
                "title" => "Data",
                "description" => "default: everything that can be copied"
              },
              "continuous" => %{
                "type" => "boolean",
                "default" => true,
                "title" => "Keep in sync",
                "description" => "off: only backfills"
              }
            },
            "required" => ["remote_env"]
          }
        },
        "interval_s" => %{
          "type" => "integer",
          "title" => "Sync every (seconds)",
          "minimum" => 60,
          "maximum" => 3600,
          "default" => 60
        },
        "dsr_forward" => %{
          "type" => "boolean",
          "default" => false,
          "title" => "Report erasures",
          "description" =>
            "Sends salted hashes of people erased in a synced environment, so the other side can erase them too"
        }
      },
      "required" => ["url", "share_key"]
    }

  @impl true
  def capabilities, do: ~w(ket_peer otel_federated telemetry_sink)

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

  @impl true
  def sync(install, args, opts), do: Sync.run(install, args, opts)

  # --- push (21 §9.4) -------------------------------------------------------------------------------------------------

  @impl true
  def forward_signals(%{id: id}) do
    case Peers.get(id) do
      %{hello: %{"share" => %{"push" => push}}} when is_list(push) -> push
      _ -> []
    end
  end

  @impl true
  def forward(install, signal, req) do
    headers = install.credentials["headers"] || %{}

    case signal do
      "events" -> events(install, req["events"], headers["x-ket-forwarded"])
      "alerts" -> each(req["alerts"], &post(install, "/api/v1/peering/alerts_push", &1, []))
      _ -> post(install, "/otlp/v1/" <> signal, req, Map.to_list(headers))
    end
  end

  # requests the edge takes; the uuids and a batch id made of them let a repeated one through once
  defp events(install, events, via) do
    mark = %{"$peer" => Instance.name(), "$peer_via" => String.split(via || "", ",", trim: true)}

    events
    |> Enum.map(fn e -> Map.update(e, "properties", mark, &Map.merge(&1 || %{}, mark)) end)
    |> Enum.chunk_while({[], 0}, &chunk/2, fn {acc, _} -> {:cont, Enum.reverse(acc), nil} end)
    |> each(fn chunk ->
      ids = Enum.map_join(chunk, & &1["uuid"])
      <<id::binary-16, _::binary>> = :crypto.hash(:sha256, ids)

      post(
        install,
        "/i/v1/batch",
        %{
          "batch_id" => Ecto.UUID.load!(id),
          "sent_at" => System.os_time(:millisecond),
          "trust_timestamps" => true,
          "events" => chunk
        },
        []
      )
    end)
  end

  defp chunk(event, {acc, size}) do
    n = event |> Jason.encode!() |> byte_size()

    if acc != [] and (length(acc) == @max_events or size + n > @max_event_bytes),
      do: {:cont, Enum.reverse(acc), {[event], n}},
      else: {:cont, {[event | acc], size + n}}
  end

  # up to the first that fails; what was sent before goes again with the retry
  defp each(list, fun) do
    Enum.reduce_while(list || [], :ok, fn x, :ok ->
      case fun.(x) do
        :ok -> {:cont, :ok}
        other -> {:halt, other}
      end
    end)
  end

  defp post(install, path, body, headers) do
    opts = [key: install.credentials["share_key"], body: body, headers: headers]

    case Client.request(:post, Remote.base(install), path, opts) do
      {:ok, _} -> :ok
      {:error, e} -> refused(e)
    end
  end

  # the answers of the peer that pass with time keep the batch, the rest drop it
  defp refused(%Error{code: :rate_limited, details: d}),
    do: {:retry, (d[:retry_after] || 1) * 1000}

  defp refused(%Error{code: :upstream_error, details: %{remote_status: s}} = e) do
    if s in [408, 502, 503, 504], do: {:retry, nil}, else: {:error, e.message}
  end

  defp refused(%Error{code: :upstream_error, details: %{reason: r}} = e)
       when r in ["blocked", "too_large"],
       do: {:error, e.message}

  defp refused(%Error{code: :upstream_error}), do: {:retry, nil}
  defp refused(e), do: {:error, e.message}

  defp unsupported(peer),
    do:
      "the other Ket is newer: upgrade this one to read #{Enum.join(peer.kinds_unsupported, ", ")}"
end

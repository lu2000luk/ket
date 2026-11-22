defmodule Ket.AI.Plugins.Call do
  @moduledoc """
  One internal, non-streamed chat call for a plugin (the `file-parser` `ocr` engine): an IR request resolved like a
  client's `model` in the environment snapshot (its first target), translated to the target's preferred chat
  format (lenient), sent through `Ket.AI.Relay`, and the answer's text and usage read back.
  """
  alias Ket.AI.{Adapter, Attempt, IR, Relay, Snapshot, Translate}
  alias Ket.Error

  @timeout_ms 120_000
  @max_body 8 * 1024 * 1024

  @doc "`{:ok, text, usage | nil}` of `ir` sent to `model`, or an error."
  @spec complete(map(), String.t(), atom(), IR.Request.t()) ::
          {:ok, String.t(), map() | nil} | {:error, Error.t()}
  def complete(snap, model, key_kind, ir) do
    with {:ok, [t | _]} <- Snapshot.resolve(snap, model, key_kind),
         {:ok, adapter} <- adapter(t.provider),
         {:ok, egress} <- egress(t),
         target = %{
           api_type: t.provider.api_type,
           upstream_model: t.upstream_model,
           slug: t.provider.slug
         },
         ir = %{ir | model: t.upstream_model, stream: false},
         {:ok, ir, notes} <- Translate.adjust(ir, :oa_chat, egress, target, :lenient),
         {:ok, %{body: body}} <- Translate.encode(ir, egress, target, notes),
         {:ok, raw} <- send_body(t, adapter, egress, body) do
      case Ket.AI.Usage.decode(raw) do
        %{} = json ->
          r = Translate.codec(egress).decode_response(json)
          {:ok, IR.text(r.content), r.usage}

        _ ->
          {:error, Error.new(:upstream_error, "the model's answer is not JSON")}
      end
    end
  end

  defp adapter(p) do
    case Adapter.module(p) do
      {:ok, m} -> {:ok, m}
      :error -> {:error, Error.new(:unsupported_feature, "provider #{p.slug} is custom")}
    end
  end

  defp egress(t) do
    case Translate.pick_format(
           :oa_chat,
           Adapter.formats(t.provider, :chat, t.upstream_model, nil)
         ) do
      nil -> {:error, Error.new(:unsupported_feature, "#{t.provider.slug} serves no chat format")}
      f -> {:ok, f}
    end
  end

  defp send_body(t, adapter, egress, body) do
    attempt = %Attempt{format: egress, upstream_model: t.upstream_model, body: body}

    with {:ok, up} <- adapter.build(t.provider, attempt, ""),
         {:ok, r} <- open(up) do
      case Relay.read_body(r, @max_body, @timeout_ms) do
        {:ok, b} when r.status in 200..299 ->
          {:ok, b}

        {:ok, _} ->
          {:error, Error.new(:upstream_error, "the provider answered #{r.status}")}

        {:error, :timeout} ->
          {:error, Error.new(:upstream_timeout, "the provider did not finish in time")}

        {:error, _} ->
          {:error, Error.new(:upstream_error, "the provider's answer could not be read")}
      end
    end
  end

  defp open(up) do
    case Relay.open(up, ttfb_ms: @timeout_ms) do
      {:ok, r} ->
        {:ok, r}

      {:error, :timeout} ->
        {:error, Error.new(:upstream_timeout, "the provider did not answer in time")}

      {:error, _} ->
        {:error, Error.new(:upstream_error, "could not reach the provider")}
    end
  end
end

defmodule Ket.AI.Plugins.Call do
  @moduledoc """
  One internal, non-streamed chat call for a plugin (the `file-parser` `ocr` engine): an IR request resolved like a
  client's `model` in the environment snapshot (its first target), translated to the target's preferred chat
  format (lenient), sent through `Ket.AI.Internal.request/5`, and the answer's text and usage read back.
  """
  alias Ket.AI.{Adapter, Attempt, Internal, IR, Snapshot, Translate, Usage}
  alias Ket.Error

  @timeout_ms 120_000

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
      case Usage.decode(raw) do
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

    case Internal.request(adapter, t.provider, attempt, "", @timeout_ms) do
      {:ok, %{status: s, body: b}} when s in 200..299 ->
        {:ok, b}

      {:ok, %{status: s, body: b}} ->
        {:error, Adapter.upstream_failure(t.provider, s, b, "the provider answered #{s}")}

      {:error, _} = e ->
        e
    end
  end
end

defmodule Ket.AI.Formats do
  @moduledoc """
  Ingress formats (04 §2.1, §3.2 step 3): `:oa_chat` (OpenAI Chat Completions), `:oa_resp` (OpenAI Responses),
  `:an_msg` (Anthropic Messages) and `:gm_gen` (Gemini generateContent). `parse/3` builds the request the proxy
  routes; `error/3` and `stream_error/2` render a `Ket.Error` in the format's native envelope (§2.4, §3.5) so SDKs
  parse it.

  Gemini bodies are not decoded (lever L1 of §19: the model is in the path and passthrough forwards the bytes).
  """
  alias Ket.AI.Usage
  alias Ket.Error

  @type format :: :oa_chat | :oa_resp | :an_msg | :gm_gen
  @type request :: %{
          format: format(),
          op: :chat | :count_tokens,
          model: String.t() | nil,
          stream: boolean(),
          body: map() | nil,
          raw: binary(),
          est_input_tokens: non_neg_integer()
        }

  @doc """
  Parses an ingress body. `opts`: `op` (`:chat` default, `:count_tokens`), and for `:gm_gen` the path's `model`
  and `stream`.
  """
  @spec parse(format(), binary(), keyword()) :: {:ok, request()} | {:error, Error.t()}
  def parse(:gm_gen, raw, opts) do
    {:ok,
     %{
       format: :gm_gen,
       op: Keyword.get(opts, :op, :chat),
       model: opts[:model],
       stream: Keyword.get(opts, :stream, false),
       body: nil,
       raw: raw,
       est_input_tokens: div(byte_size(raw), 4)
     }}
  end

  def parse(format, raw, opts) do
    op = Keyword.get(opts, :op, :chat)

    with %{} = body <- Usage.decode(raw) || :not_json,
         :ok <- model_field(body["model"]),
         :ok <- stateless(format, body) do
      {:ok,
       %{
         format: format,
         op: op,
         model: if(is_binary(body["model"]), do: body["model"]),
         stream: op == :chat and body["stream"] == true,
         body: body,
         raw: raw,
         est_input_tokens: div(byte_size(raw), 4)
       }}
    else
      :not_json -> {:error, Error.new(:invalid_input, "the body is not a JSON object")}
      {:error, _} = e -> e
    end
  end

  defp model_field(m) when is_binary(m) and byte_size(m) <= 512, do: :ok
  defp model_field(m) when m in [nil, :null], do: :ok

  defp model_field(_),
    do: {:error, Error.new(:invalid_input, "model is a string of at most 512 bytes")}

  # 04 §2.1: the Responses ingress is the stateless subset
  defp stateless(:oa_resp, %{"store" => true}),
    do:
      {:error, Error.new(:unsupported_feature, "store: true is not supported (Ket is stateless)")}

  defp stateless(:oa_resp, %{"previous_response_id" => id}) when is_binary(id),
    do: {:error, Error.new(:unsupported_feature, "previous_response_id needs server state")}

  defp stateless(_, _), do: :ok

  @doc "The error body of `format` for `e` (`request_id` the `air_` id)."
  @spec error(format(), Error.t(), String.t()) :: iodata()
  def error(format, %Error{} = e, request_id) when format in [:oa_chat, :oa_resp] do
    :json.encode(%{
      "error" => %{
        "message" => e.message,
        "type" => oa_type(e.status),
        "code" => Atom.to_string(e.code),
        "param" => :null,
        "ket_request_id" => request_id
      }
    })
  end

  def error(:an_msg, %Error{} = e, request_id) do
    :json.encode(%{
      "type" => "error",
      "error" => %{"type" => an_type(e.status), "message" => e.message},
      "ket" => %{"code" => Atom.to_string(e.code), "request_id" => request_id}
    })
  end

  def error(:gm_gen, %Error{} = e, request_id) do
    :json.encode(%{
      "error" => %{
        "code" => e.status,
        "status" => gm_status(e.status),
        "message" => e.message,
        "details" => [
          %{
            "@type" => "ket.dev/ErrorInfo",
            "code" => Atom.to_string(e.code),
            "request_id" => request_id
          }
        ]
      }
    })
  end

  @doc "A mid-stream error event in `format`'s stream framing (§3.5)."
  @spec stream_error(format(), Error.t(), String.t()) :: iodata()
  def stream_error(:oa_chat, e, rid),
    do: ["data: ", error(:oa_chat, e, rid), "\n\ndata: [DONE]\n\n"]

  def stream_error(:oa_resp, e, rid) do
    body =
      :json.encode(%{
        "type" => "error",
        "code" => Atom.to_string(e.code),
        "message" => e.message,
        "param" => :null,
        "ket_request_id" => rid
      })

    ["event: error\ndata: ", body, "\n\n"]
  end

  def stream_error(:an_msg, e, rid), do: ["event: error\ndata: ", error(:an_msg, e, rid), "\n\n"]
  def stream_error(:gm_gen, e, rid), do: ["data: ", error(:gm_gen, e, rid), "\n\n"]

  defp oa_type(401), do: "authentication_error"
  defp oa_type(403), do: "permission_error"
  defp oa_type(404), do: "not_found_error"
  defp oa_type(402), do: "insufficient_quota"
  defp oa_type(429), do: "rate_limit_error"
  defp oa_type(s) when s >= 500, do: "api_error"
  defp oa_type(_), do: "invalid_request_error"

  defp an_type(401), do: "authentication_error"
  defp an_type(403), do: "permission_error"
  defp an_type(404), do: "not_found_error"
  defp an_type(413), do: "request_too_large"
  defp an_type(429), do: "rate_limit_error"
  defp an_type(503), do: "overloaded_error"
  defp an_type(s) when s >= 500, do: "api_error"
  defp an_type(_), do: "invalid_request_error"

  defp gm_status(401), do: "UNAUTHENTICATED"
  defp gm_status(402), do: "RESOURCE_EXHAUSTED"
  defp gm_status(403), do: "PERMISSION_DENIED"
  defp gm_status(404), do: "NOT_FOUND"
  defp gm_status(429), do: "RESOURCE_EXHAUSTED"
  defp gm_status(503), do: "UNAVAILABLE"
  defp gm_status(504), do: "DEADLINE_EXCEEDED"
  defp gm_status(s) when s >= 500, do: "INTERNAL"
  defp gm_status(_), do: "INVALID_ARGUMENT"
end

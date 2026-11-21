defmodule Ket.Scripts.Bridge.Router do
  @moduledoc false
  # Plain Plug (03 §5.2): no Phoenix pipeline. Wire format in runtime/host/README.md.
  @behaviour Plug
  import Plug.Conn

  alias Ket.Scripts.Bridge.{Dispatch, Registry}

  @max_body 1_048_576
  @batch 2..32
  @status %{
    forbidden_capability: 403,
    deadline_exceeded: 408,
    rate_limited: 429,
    invalid_input: 400,
    not_found: 404,
    conflict: 409,
    connector_error: 502,
    upstream_error: 502,
    quota_exceeded: 429,
    unavailable: 503
  }

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", path_info: ["bridge", "v1", "bundle", key]} = conn, _opts) do
    key = URI.decode(key)
    source = Application.get_env(:ket, Ket.Scripts.Bridge, [])[:bundle_source]
    found = if source, do: source.fetch(key), else: Registry.bundle(key)

    :telemetry.execute([:ket, :scripts, :bridge, :bundle], %{}, %{
      key: key,
      found: found != :error
    })

    case found do
      {:ok, bundle} -> json(conn, 200, bundle)
      :error -> problem(conn, :not_found, "no such version")
    end
  end

  def call(%{method: "POST", path_info: ["bridge", "v1", op]} = conn, _opts) do
    with {:ok, body, conn} <- body(conn),
         {:ok, call} <- authorize(conn, op) do
      case op do
        "batch" -> batch(conn, call, body)
        "invocation.complete" -> single(conn, op, body, &Dispatch.complete(call, &1))
        _ -> single(conn, op, body, &Dispatch.run(call, op, &1))
      end
    else
      {:error, conn, code, msg} -> problem(conn, code, msg)
    end
  end

  def call(conn, _opts), do: problem(conn, :not_found, "no such route")

  defp authorize(conn, op) do
    inv = conn |> get_req_header("ket-invocation") |> List.first()

    case Dispatch.authorize(inv, tail: op == "invocation.complete") do
      {:ok, call} ->
        {:ok, Map.put(call, :request_id, conn |> get_req_header("x-request-id") |> List.first())}

      {:error, code, msg, _} ->
        {:error, conn, code, msg}
    end
  end

  defp body(conn) do
    case read_body(conn, length: @max_body, read_length: 65_536) do
      {:ok, raw, conn} -> {:ok, raw, conn}
      _ -> {:error, conn, :invalid_input, "request body is over #{@max_body} bytes"}
    end
  end

  defp single(conn, op, raw, run) do
    with {:ok, args} <- args(op, raw, get_req_header(conn, "ket-target-url")),
         {:ok, data} <- run.(args) do
      json(conn, 200, %{ok: true, data: data})
    else
      {:error, code, msg, details} -> problem(conn, code, msg, details)
    end
  end

  # a plain fetch() from Egress (ket-target-url) is a raw HTTP pass-through (03 §5.5), not our JSON envelope;
  # utils.fetch sends net.fetch as a normal {args} call
  defp args("net.fetch", _raw, [_ | _]), do: {:ok, %{}}

  defp args(_op, raw, _target) do
    case Jason.decode(raw) do
      {:ok, %{} = doc} -> {:ok, Map.get(doc, "args", %{})}
      _ -> {:error, :invalid_input, "body must be a JSON object", nil}
    end
  end

  defp batch(conn, call, raw) do
    case Jason.decode(raw) do
      {:ok, %{"ops" => ops}} when is_list(ops) and length(ops) in @batch ->
        json(conn, 200, %{results: Enum.map(ops, &batch_op(call, &1))})

      {:ok, %{"ops" => ops}} when is_list(ops) ->
        problem(conn, :invalid_input, "a batch has 2 to 32 ops, got #{length(ops)}")

      _ ->
        problem(conn, :invalid_input, ~s(body must be {"ops": [...]}))
    end
  end

  # one op of a batch; the invocation may have ended since the first op
  defp batch_op(call, %{"op" => op} = o) when op not in ["batch", "invocation.complete"] do
    with {:ok, fresh} <- Dispatch.authorize(call.inv),
         {:ok, data} <-
           Dispatch.run(Map.put(fresh, :request_id, call.request_id), op, Map.get(o, "args", %{})) do
      %{ok: true, data: data}
    else
      {:error, code, msg, details} -> %{ok: false, error: error(code, msg, details)}
    end
  end

  defp batch_op(_call, _), do: %{ok: false, error: error(:invalid_input, "bad batch entry", nil)}

  defp error(code, msg, details),
    do: Map.merge(%{code: code, message: msg}, if(details, do: %{details: details}, else: %{}))

  defp problem(conn, code, msg, details \\ nil) do
    status = Map.fetch!(@status, code)

    body =
      Map.merge(
        %{
          type: "urn:ket:problem:#{code}",
          title: Atom.to_string(code),
          status: status,
          code: code,
          detail: msg
        },
        if(details, do: %{details: details}, else: %{})
      )

    conn
    |> put_resp_content_type("application/problem+json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp json(conn, status, body) do
    case Jason.encode(body) do
      {:ok, out} -> conn |> put_resp_content_type("application/json") |> send_resp(status, out)
      {:error, _} -> problem(conn, :upstream_error, "result is not JSON-encodable")
    end
  end
end

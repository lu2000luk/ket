defmodule KetSdk.HTTP do
  @moduledoc """
  The HTTP adapter behaviour. Configure it with `adapter: Module` or `adapter: {Module, arg}`; `arg` (default `nil`)
  is passed back to every call. The default is `KetSdk.HTTP.Httpc` (OTP `:httpc`, no dependencies).

  A request is `%{method: :get | :post, url: String.t(), headers: [{name, value}], body: iodata() | nil,
  timeout: ms}`. The adapter must return within `timeout` and must not raise for network errors: it answers
  `{:ok, status, headers, body}` (header names lowercase, the body as received, still encoded if the response has
  `content-encoding`) or `{:error, reason}`, which the SDK treats as a network error.
  """

  @type request :: %{
          method: :get | :post,
          url: String.t(),
          headers: [{String.t(), String.t()}],
          body: iodata() | nil,
          timeout: pos_integer()
        }
  @type response :: {:ok, 100..599, [{String.t(), String.t()}], binary()} | {:error, term()}

  @callback request(request(), arg :: term()) :: response()

  @doc """
  Optional: opens a streamed GET (the flag stream, 05 §6.4) and returns a handle at once. The adapter then sends
  `{:ket_stream, handle, msg}` to `owner`, `msg` being `{:status, status, headers}` first, then `{:data, chunk}`
  per chunk, and last `:done` or `{:error, reason}`. Without it the SDK polls.
  """
  @callback stream(request(), arg :: term(), owner :: pid()) :: {:ok, term()} | {:error, term()}
  @doc "Optional: stops a stream opened by `stream/3`; no message follows."
  @callback cancel(handle :: term(), arg :: term()) :: :ok
  @optional_callbacks stream: 3, cancel: 2

  @doc false
  @spec request(module() | {module(), term()}, request()) :: response()
  def request(adapter, req) do
    {mod, arg} = if is_tuple(adapter), do: adapter, else: {adapter, nil}
    mod.request(req, arg)
  rescue
    e -> {:error, e}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @doc false
  def stream(adapter, req, owner) do
    {mod, arg} = if is_tuple(adapter), do: adapter, else: {adapter, nil}
    Code.ensure_loaded(mod)

    if function_exported?(mod, :stream, 3),
      do: mod.stream(req, arg, owner),
      else: {:error, :not_supported}
  rescue
    e -> {:error, e}
  end

  @doc false
  def cancel(adapter, handle) do
    {mod, arg} = if is_tuple(adapter), do: adapter, else: {adapter, nil}
    if function_exported?(mod, :cancel, 2), do: mod.cancel(handle, arg)
    :ok
  rescue
    _ -> :ok
  end

  @doc false
  def header(headers, name) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end)
  end
end

defmodule KetSdk.HTTP.Httpc do
  @moduledoc "The default adapter, on OTP `:httpc` (TLS verified against the OS trust store)."
  @behaviour KetSdk.HTTP

  @impl true
  def request(%{method: method, url: url, headers: headers, timeout: timeout} = req, _arg) do
    {ctype, headers} = List.keytake(headers, "content-type", 0) || {nil, headers}
    hs = for {k, v} <- headers, do: {String.to_charlist(k), String.to_charlist(v)}
    url = String.to_charlist(url)

    request =
      case method do
        :get ->
          {url, hs}

        :post ->
          ct = elem(ctype || {"", "application/octet-stream"}, 1)
          {url, hs, String.to_charlist(ct), IO.iodata_to_binary(req.body || "")}
      end

    http = [timeout: timeout, connect_timeout: timeout, ssl: ssl(), autoredirect: false]

    case :httpc.request(method, request, http, body_format: :binary) do
      {:ok, {{_, status, _}, rh, body}} ->
        {:ok, status, headers(rh), body}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def stream(req, _arg, owner), do: {:ok, spawn(fn -> relay(req, owner) end)}

  @impl true
  def cancel(pid, _arg) do
    send(pid, :ket_cancel)
    :ok
  end

  # one process per stream: httpc delivers to the process that asked, which relays in the adapter's message shape
  defp relay(req, owner) do
    mref = Process.monitor(owner)
    hs = for {k, v} <- req.headers, do: {String.to_charlist(k), String.to_charlist(v)}
    http = [connect_timeout: req.timeout, ssl: ssl(), autoredirect: false]
    opts = [sync: false, stream: :self, body_format: :binary]

    case :httpc.request(:get, {String.to_charlist(req.url), hs}, http, opts) do
      {:ok, ref} -> relay_loop(ref, owner, mref)
      {:error, reason} -> send(owner, {:ket_stream, self(), {:error, reason}})
    end
  end

  defp relay_loop(ref, owner, mref) do
    out = &send(owner, {:ket_stream, self(), &1})

    receive do
      {:http, {^ref, :stream_start, hs}} ->
        out.({:status, 200, headers(hs)})
        relay_loop(ref, owner, mref)

      {:http, {^ref, :stream, chunk}} ->
        out.({:data, chunk})
        relay_loop(ref, owner, mref)

      {:http, {^ref, :stream_end, _}} ->
        out.(:done)

      {:http, {^ref, {{_, status, _}, hs, _body}}} ->
        out.({:status, status, headers(hs)})
        out.(:done)

      {:http, {^ref, {:error, reason}}} ->
        out.({:error, reason})

      :ket_cancel ->
        :httpc.cancel_request(ref)

      {:DOWN, ^mref, _, _, _} ->
        :httpc.cancel_request(ref)
    end
  end

  defp headers(hs), do: for({k, v} <- hs, do: {String.downcase(to_string(k)), to_string(v)})

  defp ssl do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
  end
end

defmodule KetSdk.FakeAdapter do
  @moduledoc """
  A test adapter. `{KetSdk.FakeAdapter, pid}` sends `{:ket_req, from, req}` to `pid` and waits for
  `reply(from, response)`, so a test decides every answer and its order. `{KetSdk.FakeAdapter, {:auto, pid}}`
  reports the request and answers 200 at once.
  """
  @behaviour KetSdk.HTTP

  @impl true
  def request(req, {:auto, pid}) do
    send(pid, {:ket_req, self(), req})
    {:ok, 200, [], "{}"}
  end

  def request(req, pid) do
    send(pid, {:ket_req, self(), req})

    receive do
      {:ket_resp, resp} -> resp
    after
      min(req.timeout, 5000) -> {:error, :timeout}
    end
  end

  def reply(from, resp), do: send(from, {:ket_resp, resp})

  # streams: the test gets `{:ket_stream_open, handle, req, owner}` and sends `{:ket_stream, handle, msg}` to owner
  @impl true
  def stream(_req, {:auto, _}, _owner), do: {:error, :not_supported}

  def stream(req, pid, owner) do
    ref = make_ref()
    send(pid, {:ket_stream_open, ref, req, owner})
    {:ok, ref}
  end

  @impl true
  def cancel(ref, {:auto, _}), do: ref && :ok

  def cancel(ref, pid) do
    send(pid, {:ket_stream_cancel, ref})
    :ok
  end
end

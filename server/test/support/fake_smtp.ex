defmodule Ket.Test.FakeSMTP do
  @moduledoc """
  A plain-text SMTP server for tests (roadmap #116), on 127.0.0.1 port 0: EHLO (AUTH PLAIN, no STARTTLS), AUTH,
  MAIL, RCPT, DATA, QUIT. Each accepted message is sent to the owner as `{:fake_smtp, commands, data}`.
  `reject: code` answers RCPT with that code (e.g. 550, a permanent failure). Serves `sessions` connections
  (default 5).
  """
  use Boundary, check: [in: false, out: false]

  @doc "Starts the server for `owner` (unlinked; it stops after its sessions or 10 s idle): `{port, pid}`."
  def start(owner, opts \\ []) do
    {:ok, l} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :line,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(l)

    {:ok, pid} =
      Task.start(fn ->
        for _ <- 1..Keyword.get(opts, :sessions, 5), do: session(l, owner, opts)
        :gen_tcp.close(l)
      end)

    {port, pid}
  end

  defp session(l, owner, opts) do
    case :gen_tcp.accept(l, 10_000) do
      {:ok, s} ->
        :ok = :gen_tcp.send(s, "220 fake ESMTP\r\n")
        loop(s, owner, opts, [])

      {:error, _} ->
        :ok
    end
  end

  defp loop(s, owner, opts, cmds) do
    case :gen_tcp.recv(s, 0, 10_000) do
      {:ok, line} -> command(String.trim_trailing(line, "\r\n"), s, owner, opts, cmds)
      {:error, _} -> :gen_tcp.close(s)
    end
  end

  defp command(line, s, owner, opts, cmds) do
    up = String.upcase(line)

    cond do
      String.starts_with?(up, "EHLO") ->
        reply(s, "250-fake\r\n250 AUTH PLAIN LOGIN\r\n", owner, opts, [line | cmds])

      String.starts_with?(up, "HELO") ->
        reply(s, "250 fake\r\n", owner, opts, [line | cmds])

      String.starts_with?(up, "AUTH") ->
        reply(s, "235 ok\r\n", owner, opts, [line | cmds])

      String.starts_with?(up, "RCPT") and opts[:reject] != nil ->
        reply(s, "#{opts[:reject]} mailbox unavailable\r\n", owner, opts, [line | cmds])

      up == "DATA" ->
        :gen_tcp.send(s, "354 go\r\n")
        data = data(s, [])
        send(owner, {:fake_smtp, Enum.reverse(cmds), data})
        reply(s, "250 queued as fake\r\n", owner, opts, [line | cmds])

      up == "QUIT" ->
        :gen_tcp.send(s, "221 bye\r\n")
        :gen_tcp.close(s)

      true ->
        reply(s, "250 ok\r\n", owner, opts, [line | cmds])
    end
  end

  defp reply(s, text, owner, opts, cmds) do
    :gen_tcp.send(s, text)
    loop(s, owner, opts, cmds)
  end

  defp data(s, acc) do
    {:ok, line} = :gen_tcp.recv(s, 0, 10_000)

    if line == ".\r\n",
      do: acc |> Enum.reverse() |> IO.iodata_to_binary(),
      else: data(s, [line | acc])
  end
end

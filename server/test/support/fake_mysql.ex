defmodule Ket.Test.FakeMySQL do
  @moduledoc """
  A MySQL wire-protocol server for connector tests (no MySQL container, Milestone B ruling): handshake v10 with
  `mysql_native_password` (checks `username` / `password`), COM_QUERY (text results), COM_STMT_PREPARE / EXECUTE
  (binary results, read-only cursors with COM_STMT_FETCH), COM_STMT_CLOSE / RESET, COM_PING, COM_QUIT.

  Server behaviour it emulates: `SET SESSION TRANSACTION READ ONLY`, `START TRANSACTION [READ ONLY]`, `BEGIN`,
  `COMMIT`, `ROLLBACK` (status flags), writes (INSERT / UPDATE / DELETE / REPLACE / CREATE / DROP / ALTER /
  TRUNCATE) in a read-only transaction fail with 1792, `SET SESSION max_execution_time = N` makes `SELECT
  SLEEP(s)` fail with 3024 after N ms. Everything else goes to `handler.(sql, params)`, which returns `{:rows,
  columns, rows}`, `{:ok, affected_rows, last_insert_id}` or `{:error, code, message}`. `statements/1` lists every
  statement received (text and prepared), oldest first. `users:` (`%{name => password}`) adds logins beside
  `username`/`password`; `statements_by/2` lists the text statements one login ran (the Doris SQL editor's env
  users, #197).
  """
  use Boundary, check: [in: false, out: false]

  import Bitwise

  defstruct [:port, :store, :listener]

  @caps 0x1 ||| 0x2 ||| 0x8 ||| 0x200 ||| 0x2000 ||| 0x8000 ||| 0x10000 ||| 0x20000 ||| 0x80000
  @caps_lo @caps &&& 0xFFFF
  @caps_hi @caps >>> 16
  @autocommit 0x2
  @in_trans 0x1
  @cursor_exists 0x40
  @last_row_sent 0x80
  @write ~w(insert update delete replace create drop alter truncate)

  def start(opts \\ []) do
    {:ok, store} =
      Agent.start(fn ->
        %{
          log: [],
          by_user: [],
          labels: [],
          prepared: [],
          handler: opts[:handler] || fn _sql, _params -> {:ok, 0, 0} end
        }
      end)

    {:ok, l} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    user = Keyword.get(opts, :username, "app")
    pass = Keyword.get(opts, :password, "pw")
    users = Map.put(Keyword.get(opts, :users, %{}), user, pass)
    acceptor = spawn(fn -> accept(l, store, users, 1) end)
    :ok = :gen_tcp.controlling_process(l, acceptor)
    %__MODULE__{port: port, store: store, listener: acceptor}
  end

  def stop(%__MODULE__{store: store, listener: l}) do
    Process.exit(l, :kill)
    Agent.stop(store)
  end

  @doc "Every statement received, oldest first."
  def statements(%__MODULE__{store: s}), do: Agent.get(s, &Enum.reverse(&1.log))

  @doc "The text statements the login `user` ran, oldest first."
  def statements_by(%__MODULE__{store: s}, user),
    do: Agent.get(s, &for({^user, sql} <- Enum.reverse(&1.by_user), do: sql))

  def set_handler(%__MODULE__{store: s}, fun), do: Agent.update(s, &%{&1 | handler: fun})

  @doc "The labels of committed `BEGIN WITH LABEL` transactions, oldest first."
  def labels(%__MODULE__{store: s}), do: Agent.get(s, &Enum.reverse(&1.labels))

  @doc """
  Marks `label` as the label of a transaction still in PREPARE (began, never committed): `BEGIN WITH LABEL` answers
  "already been used" and `SHOW TRANSACTION WHERE LABEL = '<label>'` reports `PREPARE`.
  """
  def put_prepared(%__MODULE__{store: s}, label),
    do: Agent.update(s, &%{&1 | prepared: [label | &1.prepared]})

  defp accept(l, store, creds, id) do
    case :gen_tcp.accept(l) do
      {:ok, sock} ->
        pid = spawn(fn -> receive(do: (:go -> session(sock, store, creds, id))) end)
        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, :go)
        accept(l, store, creds, id + 1)

      {:error, _} ->
        :ok
    end
  end

  # --- packets ------------------------------------------------------------------------------------------------------

  defp send_packets(sock, payloads, seq) do
    data =
      payloads
      |> Enum.with_index(seq)
      |> Enum.map(fn {p, i} ->
        p = IO.iodata_to_binary(p)
        <<byte_size(p)::24-little, rem(i, 256)::8, p::binary>>
      end)

    :gen_tcp.send(sock, data)
  end

  defp recv_packet(sock, buf) do
    case buf do
      <<len::24-little, seq::8, payload::binary-size(len), rest::binary>> ->
        {:ok, seq, payload, rest}

      _ ->
        case :gen_tcp.recv(sock, 0) do
          {:ok, data} -> recv_packet(sock, buf <> data)
          {:error, _} = e -> e
        end
    end
  end

  defp lenenc_int(n) when n < 251, do: <<n>>
  defp lenenc_int(n) when n < 0x10000, do: <<0xFC, n::16-little>>
  defp lenenc_int(n) when n < 0x1000000, do: <<0xFD, n::24-little>>
  defp lenenc_int(n), do: <<0xFE, n::64-little>>

  defp lenenc_str(s), do: [lenenc_int(byte_size(s)), s]

  defp take_lenenc_int(<<n, rest::binary>>) when n < 251, do: {n, rest}
  defp take_lenenc_int(<<0xFC, n::16-little, rest::binary>>), do: {n, rest}
  defp take_lenenc_int(<<0xFD, n::24-little, rest::binary>>), do: {n, rest}
  defp take_lenenc_int(<<0xFE, n::64-little, rest::binary>>), do: {n, rest}

  defp take_lenenc_str(bin) do
    {n, rest} = take_lenenc_int(bin)
    <<s::binary-size(^n), rest::binary>> = rest
    {s, rest}
  end

  defp ok(st, affected \\ 0, last_id \\ 0),
    do: [<<0>>, lenenc_int(affected), lenenc_int(last_id), <<status(st)::16-little, 0::16>>]

  defp err(code, msg), do: [<<0xFF, code::16-little, "#HY000">>, msg]
  defp eof(flags), do: <<0xFE, 0::16, flags::16-little>>
  defp status(st), do: @autocommit ||| if(st.in_trans, do: @in_trans, else: 0)

  # --- connection phase ---------------------------------------------------------------------------------------------

  defp session(sock, store, users, id) do
    scramble = for(_ <- 1..20, into: "", do: <<Enum.random(?a..?z)>>)
    <<s1::binary-size(8), s2::binary-size(12)>> = scramble

    greeting = [
      <<10>>,
      "8.0.36-ket-fake",
      <<0, id::32-little>>,
      s1,
      <<0, @caps_lo::16-little, 45, @autocommit::16-little, @caps_hi::16-little, 21>>,
      <<0::80>>,
      s2,
      <<0>>,
      "mysql_native_password",
      <<0>>
    ]

    send_packets(sock, [greeting], 0)

    with {:ok, _seq, resp, rest} <- recv_packet(sock, "") do
      <<_caps::32-little, _max::32-little, _cs, _::binary-size(23), rest_resp::binary>> = resp
      [got_user, after_user] = :binary.split(rest_resp, <<0>>)
      {auth, _} = take_lenenc_str(after_user)

      pass = Map.get(users, got_user)

      if pass != nil and auth == native(pass, scramble) do
        st = %{
          user: got_user,
          in_trans: false,
          tx_ro: false,
          session_ro: false,
          max_exec: 0,
          stmts: %{},
          next: 1,
          cursors: %{},
          label: nil
        }

        send_packets(sock, [ok(st)], 2)
        loop(sock, store, st, rest)
      else
        send_packets(sock, [err(1045, "Access denied for user '#{got_user}'")], 2)
        :gen_tcp.close(sock)
      end
    end
  end

  defp native(pass, scramble) do
    h1 = :crypto.hash(:sha, pass)
    h3 = :crypto.hash(:sha, scramble <> :crypto.hash(:sha, h1))
    :crypto.exor(h1, h3)
  end

  # --- command phase ------------------------------------------------------------------------------------------------

  defp loop(sock, store, st, buf) do
    case recv_packet(sock, buf) do
      {:ok, _seq, payload, rest} ->
        case command(payload, store, st) do
          {:reply, packets, st} ->
            send_packets(sock, packets, 1)
            loop(sock, store, st, rest)

          {:noreply, st} ->
            loop(sock, store, st, rest)

          :quit ->
            :gen_tcp.close(sock)
        end

      {:error, _} ->
        :ok
    end
  end

  defp command(<<0x01>>, _store, _st), do: :quit
  defp command(<<0x0E>>, _store, st), do: {:reply, [ok(st)], st}

  defp command(<<0x03, sql::binary>>, store, st) do
    {result, st} = run(sql, [], store, st)
    {:reply, result_packets(result, st, :text, false), st}
  end

  defp command(<<0x16, sql::binary>>, store, st) do
    log(store, {:prepare, sql})
    id = st.next
    n = count_params(sql)
    defs = for i <- 1..n//1, do: column_def("?#{i}", 0xFD, 45)
    params = if n > 0, do: defs ++ [eof(0)], else: []
    st = %{st | next: id + 1, stmts: Map.put(st.stmts, id, {sql, n})}
    {:reply, [<<0, id::32-little, 0::16, n::16-little, 0, 0::16>> | params], st}
  end

  defp command(<<0x17, id::32-little, flags, _iter::32-little, rest::binary>>, store, st) do
    {sql, n} = Map.fetch!(st.stmts, id)
    params = decode_params(rest, n)
    {result, st} = run(sql, params, store, st)
    cursor? = flags == 1 and match?({:rows, _, _}, result)

    case result do
      {:rows, cols, rows} when cursor? ->
        st = %{st | cursors: Map.put(st.cursors, id, {cols, rows})}

        packets =
          [lenenc_int(length(cols))] ++
            col_defs(cols, rows) ++ [eof(status(st) ||| @cursor_exists)]

        {:reply, packets, st}

      _ ->
        {:reply, result_packets(result, st, :binary, false), st}
    end
  end

  defp command(<<0x1C, id::32-little, n::32-little>>, _store, st) do
    {cols, rows} = Map.get(st.cursors, id, {[], []})
    {now, later} = Enum.split(rows, n)
    types = types(cols, now ++ later)
    flag = if later == [], do: @last_row_sent, else: @cursor_exists
    st = %{st | cursors: Map.put(st.cursors, id, {cols, later})}
    {:reply, Enum.map(now, &binary_row(&1, types)) ++ [eof(status(st) ||| flag)], st}
  end

  defp command(<<0x19, id::32-little>>, _store, st),
    do: {:noreply, %{st | stmts: Map.delete(st.stmts, id), cursors: Map.delete(st.cursors, id)}}

  defp command(<<0x1A, id::32-little>>, _store, st),
    do: {:reply, [ok(st)], %{st | cursors: Map.delete(st.cursors, id)}}

  defp command(<<cmd, _::binary>>, _store, st),
    do: {:reply, [err(1047, "Unknown command #{cmd}")], st}

  defp log(store, entry), do: Agent.update(store, &%{&1 | log: [entry | &1.log]})

  defp count_params(sql) do
    sql
    |> String.replace(~r/'(?:[^']|'')*'/, "")
    |> String.graphemes()
    |> Enum.count(&(&1 == "?"))
  end

  # --- statements ---------------------------------------------------------------------------------------------------

  defp run(sql, params, store, st) do
    log(store, {:query, sql, params})
    Agent.update(store, &%{&1 | by_user: [{st.user, sql} | &1.by_user]})
    norm = sql |> String.trim() |> String.downcase()
    word = norm |> String.split(~r/[^a-z]/, parts: 2) |> hd()

    cond do
      reply = doris(norm, store, st) ->
        reply

      st2 = control(norm, st) ->
        {{:ok, 0, 0}, st2}

      word in @write and (st.tx_ro or (st.session_ro and not st.in_trans)) ->
        {{:error, 1792, "Cannot execute statement in a READ ONLY transaction."}, st}

      match = Regex.run(~r/^select sleep\((\d+(?:\.\d+)?)\)/, norm) ->
        {s, _} = match |> List.last() |> Float.parse()
        sleep(round(s * 1000), st)

      true ->
        handler = Agent.get(store, & &1.handler)
        {handler.(sql, params), st}
    end
  end

  # Doris statements: `{result, state}`, or nil
  defp doris(norm, store, st) do
    cond do
      m = Regex.run(~r/^begin with label (\w+)$/, norm) ->
        label = List.last(m)

        if label in Agent.get(store, &(&1.labels ++ &1.prepared)),
          do:
            {{:error, 1105,
              "errCode = 2, detailMessage = Label [#{label}] has already been used"}, st},
          else: {{:ok, 0, 0}, %{st | in_trans: true, tx_ro: false, label: label}}

      norm == "commit" and st.label != nil ->
        Agent.update(store, &%{&1 | labels: [st.label | &1.labels]})
        {{:ok, 0, 0}, %{st | in_trans: false, label: nil}}

      norm == "rollback" ->
        {{:ok, 0, 0}, %{st | in_trans: false, tx_ro: false, label: nil}}

      true ->
        doris_admin(norm, store, st)
    end
  end

  defp doris_admin(norm, store, st) do
    cond do
      m = Regex.run(~r/^show transaction where label = '(\w+)'$/, norm) ->
        {{:rows, ~w(TransactionId Label TransactionStatus), transaction(store, List.last(m))}, st}

      String.starts_with?(norm, "kill query") ->
        {{:ok, 0, 0}, st}

      norm == "show processlist" ->
        {{:rows, ~w(Id User Host Db Command Time State QueryId Info), []}, st}

      true ->
        nil
    end
  end

  defp transaction(store, label) do
    s = Agent.get(store, & &1)

    cond do
      label in s.labels -> [["1", label, "VISIBLE"]]
      label in s.prepared -> [["1", label, "PREPARE"]]
      true -> []
    end
  end

  # session and transaction statements: the new state, or nil
  defp control("set session transaction read only", st), do: %{st | session_ro: true}
  defp control("start transaction read only", st), do: %{st | in_trans: true, tx_ro: true}

  defp control(begin, st)
       when begin in ["start transaction", "begin", "start transaction read write"],
       do: %{st | in_trans: true, tx_ro: st.session_ro}

  defp control(done, st) when done in ["commit", "rollback"],
    do: %{st | in_trans: false, tx_ro: false}

  defp control(norm, st) do
    case Regex.run(~r/^set session max_(execution|statement)_time = ([\d.]+)$/, norm) do
      [_, kind, v] ->
        {f, _} = Float.parse(v)
        %{st | max_exec: if(kind == "statement", do: round(f * 1000), else: round(f))}

      nil ->
        nil
    end
  end

  defp sleep(ms, %{max_exec: max} = st) when max > 0 and ms > max do
    Process.sleep(max)

    {{:error, 3024, "Query execution was interrupted, maximum statement execution time exceeded"},
     st}
  end

  defp sleep(ms, st) do
    Process.sleep(ms)
    {{:rows, ["sleep"], [[0]]}, st}
  end

  # --- results ------------------------------------------------------------------------------------------------------

  defp result_packets({:ok, affected, last_id}, st, _proto, _cursor),
    do: [ok(st, affected, last_id)]

  defp result_packets({:error, code, msg}, _st, _proto, _cursor), do: [err(code, msg)]

  defp result_packets({:rows, cols, rows}, st, proto, _cursor) do
    types = types(cols, rows)
    row = if proto == :text, do: &text_row/1, else: &binary_row(&1, types)

    [lenenc_int(length(cols))] ++
      col_defs(cols, rows) ++ [eof(status(st))] ++ Enum.map(rows, row) ++ [eof(status(st))]
  end

  defp col_defs(cols, rows) do
    cols
    |> Enum.zip(types(cols, rows))
    |> Enum.map(fn {name, type} -> column_def(name, type, if(type == 0xFC, do: 63, else: 45)) end)
  end

  defp column_def(name, type, charset) do
    [
      lenenc_str("def"),
      lenenc_str(""),
      lenenc_str("t"),
      lenenc_str("t"),
      lenenc_str(name),
      lenenc_str(name),
      <<0x0C, charset::16-little, 255::32-little, type, 0::16, 0, 0::16>>
    ]
  end

  # the MySQL type of each column, from its first non-null value
  defp types(cols, rows) do
    for i <- 0..(length(cols) - 1)//1 do
      rows |> Enum.map(&Enum.at(&1, i)) |> Enum.find(&(not is_nil(&1))) |> type()
    end
  end

  defp type(v) when is_integer(v), do: 0x08
  defp type(v) when is_float(v), do: 0x05
  defp type(%Decimal{}), do: 0xF6
  defp type(%Date{}), do: 0x0A
  defp type(%NaiveDateTime{}), do: 0x0C
  defp type(%{}), do: 0xF5
  defp type({:blob, _}), do: 0xFC
  defp type(_), do: 0xFD

  defp text_row(row) do
    Enum.map(row, fn
      nil -> <<0xFB>>
      v -> lenenc_str(text(v))
    end)
  end

  defp text(v) when is_binary(v), do: v
  defp text({:blob, b}), do: b
  defp text(%Decimal{} = d), do: Decimal.to_string(d, :normal)
  defp text(%Date{} = d), do: Date.to_iso8601(d)
  defp text(%NaiveDateTime{} = d), do: NaiveDateTime.to_string(d)
  defp text(%{} = m), do: Jason.encode!(m)
  defp text(v), do: to_string(v)

  defp binary_row(row, types) do
    n = length(row)

    bitmap =
      row
      |> Enum.with_index()
      |> Enum.reduce(0, fn {v, i}, acc -> if is_nil(v), do: acc ||| 1 <<< (i + 2), else: acc end)

    size = div(n + 7 + 2, 8)

    values =
      row |> Enum.zip(types) |> Enum.reject(&is_nil(elem(&1, 0))) |> Enum.map(&binary_value/1)

    [<<0, bitmap::size(size)-unit(8)-little>> | values]
  end

  defp binary_value({v, 0x08}), do: <<v::64-little-signed>>
  defp binary_value({v, 0x05}), do: <<v::64-little-float>>
  defp binary_value({%Date{year: y, month: m, day: d}, 0x0A}), do: <<4, y::16-little, m, d>>

  defp binary_value({%NaiveDateTime{} = t, 0x0C}),
    do: <<7, t.year::16-little, t.month, t.day, t.hour, t.minute, t.second>>

  defp binary_value({v, _type}), do: lenenc_str(text(v))

  # --- params -------------------------------------------------------------------------------------------------------

  defp decode_params(_rest, 0), do: []

  defp decode_params(rest, n) do
    size = div(n + 7, 8)
    <<bitmap::size(^size)-unit(8)-little, _bound, rest::binary>> = rest
    tsize = n * 2
    <<types::binary-size(^tsize), values::binary>> = rest
    types = for <<t, _unsigned <- types>>, do: t

    {params, _} =
      types
      |> Enum.with_index()
      |> Enum.map_reduce(values, fn {t, i}, vals ->
        if (bitmap >>> i &&& 1) == 1, do: {nil, vals}, else: param(t, vals)
      end)

    params
  end

  defp param(0x08, <<v::64-little-signed, rest::binary>>), do: {v, rest}
  defp param(0x05, <<v::64-little-float, rest::binary>>), do: {v, rest}
  defp param(0x01, <<v::8-signed, rest::binary>>), do: {v, rest}
  defp param(0x06, rest), do: {nil, rest}

  defp param(t, <<len, raw::binary-size(len), rest::binary>>) when t in [0x0A, 0x0B, 0x0C],
    do: {{:temporal, t, raw}, rest}

  defp param(_t, rest), do: take_lenenc_str(rest)
end

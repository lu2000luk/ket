defmodule Ket.Test.FakeStreamLoad do
  @moduledoc """
  A Doris Stream Load endpoint for the Doris backend's tests (11 §8; no Doris container, R-25): Bandit on a random
  port acting as FE and BE. `PUT /api/<db>/<table>/_stream_load` on the FE answers `307` to the BE path
  (`?be=1`) when the request carries `Expect: 100-continue` and no body (a body sent to the FE answers 400: the real
  FE does not read it and may reset the socket; a missing Expect header fails like Doris's "There is no
  100-continue header"); the BE checks basic auth, reads the JSON lines, maps them through the `jsonpaths` and `columns`
  headers (constants like `` `_batch`='x' `` included) and records the load.

  Doris behaviour: a label already loaded answers `Label Already Exists` with its job status (`FINISHED`, or what
  `put_label/3` set); `strict_mode` rows the `:reject` function refuses fail the whole load with
  `NumberFilteredRows` and an `ErrorURL` (the label stays free); `fail_next/2` makes the next requests answer the
  given HTTP statuses (backoff tests); `publish_timeout_next/1` makes the next successful labeled load answer
  `Publish Timeout` with its label left `COMMITTED` (`put_label/3` turns it `VISIBLE`). `loads/1` lists the recorded loads, oldest first (`%{table, label, headers,
  rows}`, rows as column-name maps); `requests/1` the `{:fe | :be, table}` hits.
  """
  use Boundary, check: [in: false, out: false]
  @behaviour Plug

  import Plug.Conn

  defstruct [:port, :store, :pid, :user, :password]

  @finch Ket.Test.FakeStreamLoad.Finch

  def start(opts \\ []) do
    user = Keyword.get(opts, :user, "ket")
    password = Keyword.get(opts, :password, "pw")

    {:ok, store} =
      Agent.start(fn ->
        %{
          loads: [],
          labels: %{},
          fail: [],
          publish_timeout: false,
          requests: [],
          reject: opts[:reject] || fn _row -> false end,
          auth: "Basic " <> Base.encode64("#{user}:#{password}")
        }
      end)

    {:ok, pid} =
      Bandit.start_link(
        plug: {__MODULE__, store},
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    Process.unlink(pid)
    {:ok, {_, port}} = ThousandIsland.listener_info(pid)
    ensure_finch()
    %__MODULE__{port: port, store: store, pid: pid, user: user, password: password}
  end

  def stop(%__MODULE__{store: store, pid: pid}) do
    Supervisor.stop(pid)
    Agent.stop(store)
  end

  @doc "The `Ket.Analytics.Doris.StreamLoad` target of this fake."
  def http(%__MODULE__{} = f, database \\ "ket"),
    do: %{
      url: "http://127.0.0.1:#{f.port}",
      user: f.user,
      password: f.password,
      database: database,
      finch: @finch
    }

  def loads(%__MODULE__{store: s}), do: Agent.get(s, &Enum.reverse(&1.loads))
  def requests(%__MODULE__{store: s}), do: Agent.get(s, &Enum.reverse(&1.requests))
  def fail_next(%__MODULE__{store: s}, statuses), do: Agent.update(s, &%{&1 | fail: statuses})
  def set_reject(%__MODULE__{store: s}, fun), do: Agent.update(s, &%{&1 | reject: fun})

  def publish_timeout_next(%__MODULE__{store: s}),
    do: Agent.update(s, &%{&1 | publish_timeout: true})

  def put_label(%__MODULE__{store: s}, label, status),
    do: Agent.update(s, &%{&1 | labels: Map.put(&1.labels, label, status)})

  # a Finch pool outliving the test that started it (the stream load client's `:finch`)
  defp ensure_finch do
    case Finch.start_link(name: @finch) do
      {:ok, pid} -> Process.unlink(pid)
      {:error, {:already_started, _}} -> :ok
    end
  end

  # --- Plug ---------------------------------------------------------------------------------------------------------

  @impl true
  def init(store), do: store

  @impl true
  def call(%Plug.Conn{method: "PUT", path_info: ["api", db, table, "_stream_load"]} = conn, store) do
    conn = fetch_query_params(conn)
    role = if conn.query_params["be"] == "1", do: :be, else: :fe
    Agent.update(store, &%{&1 | requests: [{role, table} | &1.requests]})

    case Agent.get_and_update(store, fn s ->
           {List.first(s.fail), %{s | fail: Enum.drop(s.fail, 1)}}
         end) do
      nil -> handle(role, conn, store, db, table)
      status -> conn |> read_all() |> elem(1) |> send_resp(status, "injected failure")
    end
  end

  def call(conn, _store), do: send_resp(conn, 404, "not found")

  defp handle(:fe, conn, _store, db, table) do
    cond do
      header(conn, "content-length") not in [nil, "0"] ->
        send_resp(conn, 400, "the FE does not read a stream load body")

      header(conn, "expect") != "100-continue" ->
        reply(conn, %{"Status" => "Fail", "Message" => "There is no 100-continue header"})

      true ->
        location = "http://127.0.0.1:#{conn.port}/api/#{db}/#{table}/_stream_load?be=1"
        conn |> put_resp_header("location", location) |> send_resp(307, "")
    end
  end

  defp handle(:be, conn, store, _db, table) do
    {body, conn} = read_all(conn)
    s = Agent.get(store, & &1)
    label = header(conn, "label")

    cond do
      get_req_header(conn, "authorization") != [s.auth] ->
        send_resp(conn, 401, "unauthorized")

      label && Map.has_key?(s.labels, label) ->
        reply(conn, %{
          "Status" => "Label Already Exists",
          "ExistingJobStatus" => s.labels[label],
          "Message" => "Label [#{label}] has already been used."
        })

      true ->
        rows = rows(conn, body)
        rejected = Enum.count(rows, s.reject)
        load(conn, store, table, label, rows, rejected)
    end
  end

  defp load(conn, _store, _table, _label, rows, rejected) when rejected > 0,
    do:
      reply(conn, %{
        "Status" => "Fail",
        "Message" => "[DATA_QUALITY_ERROR]too many filtered rows",
        "NumberTotalRows" => length(rows),
        "NumberFilteredRows" => rejected,
        "ErrorURL" => "http://127.0.0.1:#{conn.port}/api/_load_error_log?file=row-data"
      })

  defp load(conn, store, table, label, rows, 0) do
    headers = Map.new(conn.req_headers)

    timeout =
      Agent.get_and_update(store, fn s ->
        timeout = s.publish_timeout and label != nil
        status = if timeout, do: "COMMITTED", else: "FINISHED"
        labels = if label, do: Map.put(s.labels, label, status), else: s.labels
        entry = %{table: table, label: label, headers: headers, rows: rows}
        {timeout, %{s | loads: [entry | s.loads], labels: labels, publish_timeout: false}}
      end)

    reply(conn, %{
      "Status" => if(timeout, do: "Publish Timeout", else: "Success"),
      "Message" => "OK",
      "Label" => label,
      "NumberTotalRows" => length(rows),
      "NumberLoadedRows" => length(rows),
      "NumberFilteredRows" => 0
    })
  end

  defp rows(conn, body) do
    paths = conn |> header("jsonpaths") |> Kernel.||("[]") |> Jason.decode!()
    {names, constants} = columns(header(conn, "columns") || "")
    keys = Enum.map(paths, &String.trim_leading(&1, "$."))

    for line <- String.split(body, "\n", trim: true) do
      json = Jason.decode!(line)
      names |> Enum.zip(keys) |> Map.new(fn {n, k} -> {n, json[k]} end) |> Map.merge(constants)
    end
  end

  defp columns(header) do
    header
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reduce({[], %{}}, fn col, {names, consts} ->
      case String.split(col, "=", parts: 2) do
        [name, value] -> {names, Map.put(consts, unquote_name(name), String.trim(value, "'"))}
        [name] -> {names ++ [unquote_name(name)], consts}
      end
    end)
  end

  defp unquote_name(n), do: n |> String.trim() |> String.trim("`")

  defp header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp reply(conn, map),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(map))

  defp read_all(conn, acc \\ []) do
    case read_body(conn, length: 8_000_000) do
      {:ok, data, conn} -> {IO.iodata_to_binary([acc, data]), conn}
      {:more, data, conn} -> read_all(conn, [acc, data])
    end
  end
end

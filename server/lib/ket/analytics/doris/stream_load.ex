defmodule Ket.Analytics.Doris.StreamLoad do
  @moduledoc """
  Doris Stream Load (11 §4.4, §7.4): `PUT <fe>/api/<db>/<table>/_stream_load` with the JSON lines of
  `Ket.Analytics.Doris.Encoder`. The FE answers `307` to a BE without reading the body, so the FE gets a bodyless
  probe with `Expect: 100-continue` (the FE requires that header) and only the BE receives the body, with the same
  credentials (curl's `--location-trusted`). Every load carries `timezone: UTC`, as every pool session does.

  Headers: `format: json`, `read_json_by_line: true`, `strict_mode: true` (a row that does not convert fails the
  load, so the batcher's bisection finds it), `jsonpaths` + `columns` (names map the positional keys; constant
  columns such as a staging table's `_batch` are `name='value'` entries), and either `label` (the idempotency token:
  a reused label of a finished load is success) or `group_commit: sync_mode` for unlabeled small writes.

  Results: `Success` / `Publish Timeout` (committed, visible shortly) → `:ok`; `Label Already Exists` of a finished
  job → `:ok`, of a running one → a retryable `:failed`. With `visible: true` (a staging load that a transaction
  reads back at once) only a visible load is `:ok`: `Publish Timeout` and a `COMMITTED` existing job are a retryable
  `:failed`, and the retry finds the label `VISIBLE`; filtered rows or a data-quality message → `:rejected`
  (the message only, never the `ErrorURL`, which serves the rejected rows); any other failure, a non-2xx status or a
  transport error → retryable. The batcher backs off and retries everything but `:rejected`.
  """
  alias Ket.Analytics.Doris.Encoder
  alias Ket.Analytics.Error

  @max_redirects 3
  @finished ~w(FINISHED VISIBLE COMMITTED)
  @visible ~w(FINISHED VISIBLE)
  @data_error ~r/too many filtered rows|DATA_QUALITY_ERROR|data quality|filtered rows/i

  @type http :: %{
          required(:url) => String.t(),
          required(:database) => String.t(),
          optional(:user) => String.t(),
          optional(:password) => String.t(),
          optional(:finch) => atom,
          optional(:timeout) => pos_integer
        }

  @doc """
  Loads `data` (encoded rows) into `table`. Options: `:label`, `:constants` (`[{column, value}]` set on every row),
  `:timeout` (ms, default the `http` map's or 600 s), `:visible` (only a visible load is success).
  """
  @spec load(http, String.t(), [String.t()], iodata, keyword) :: :ok | {:error, term}
  def load(http, table, columns, data, opts \\ []) do
    url = "#{String.trim_trailing(http.url, "/")}/api/#{http.database}/#{table}/_stream_load"
    body = IO.iodata_to_binary(data)
    headers = headers(http, columns, opts)
    timeout = opts[:timeout] || Map.get(http, :timeout, 600_000)

    finch = Map.get(http, :finch, Ket.Analytics.Doris.Finch)

    case probe(finch, url, headers, timeout) do
      {:ok, be_url} -> send_body(finch, be_url, headers, body, timeout, opts)
      error -> error
    end
  end

  defp send_body(finch, url, headers, body, timeout, opts) do
    case put(finch, url, headers, body, timeout, 0) do
      {:ok, 200, resp} ->
        result(resp, Keyword.get(opts, :visible, false))

      {:ok, status, _} ->
        {:error, %Error{kind: :failed, code: status, message: "stream load HTTP #{status}"}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  def headers(http, columns, opts) do
    auth = Base.encode64("#{Map.get(http, :user, "root")}:#{Map.get(http, :password, "")}")
    constants = for {c, v} <- opts[:constants] || [], do: "`#{c}`='#{v}'"
    names = Enum.map(columns, &"`#{&1}`")

    [
      {"authorization", "Basic " <> auth},
      {"format", "json"},
      {"read_json_by_line", "true"},
      {"strict_mode", "true"},
      {"max_filter_ratio", "0"},
      {"timezone", "UTC"},
      {"jsonpaths", Encoder.jsonpaths(length(columns))},
      {"columns", Enum.join(names ++ constants, ",")}
    ] ++
      case opts[:label] do
        nil -> [{"group_commit", "sync_mode"}]
        label -> [{"label", label}]
      end
  end

  # the FE only redirects: ask it for the BE without sending the body (a 200 here would be an FE that loaded an
  # empty body, which the real FE never does)
  defp probe(finch, url, headers, timeout) do
    req = Finch.build(:put, url, [{"expect", "100-continue"} | headers], "")

    case Finch.request(req, finch, receive_timeout: timeout) do
      {:ok, %Finch.Response{status: s, headers: h}} when s in [301, 302, 307, 308] ->
        case List.keyfind(h, "location", 0) do
          {_, location} -> {:ok, URI.merge(url, location) |> to_string()}
          nil -> {:error, redirect_error(s)}
        end

      {:ok, %Finch.Response{status: s}} ->
        {:error, %Error{kind: :failed, code: s, message: "stream load: the FE did not redirect"}}

      {:error, reason} ->
        {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp redirect_error(s),
    do: %Error{kind: :failed, code: s, message: "stream load redirect without location"}

  defp put(_finch, _url, _headers, _body, _timeout, n) when n > @max_redirects,
    do: {:error, %Error{kind: :failed, message: "stream load: too many redirects"}}

  defp put(finch, url, headers, body, timeout, n) do
    req = Finch.build(:put, url, headers, body)

    case Finch.request(req, finch, receive_timeout: timeout) do
      {:ok, %Finch.Response{status: s, headers: h}} when s in [301, 302, 307, 308] ->
        case List.keyfind(h, "location", 0) do
          {_, location} ->
            put(finch, URI.merge(url, location) |> to_string(), headers, body, timeout, n + 1)

          nil ->
            {:error, redirect_error(s)}
        end

      {:ok, %Finch.Response{status: s, body: b}} ->
        {:ok, s, b}

      {:error, reason} ->
        {:error, reason}
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc false
  def result(body, visible \\ false) do
    case Jason.decode(body) do
      {:ok, %{"Status" => _} = r} -> status(r, visible)
      _ -> {:error, %Error{kind: :failed, message: "stream load: unreadable response"}}
    end
  end

  defp status(%{"Status" => "Success"}, _visible), do: :ok
  defp status(%{"Status" => "Publish Timeout"}, false), do: :ok

  defp status(%{"Status" => "Publish Timeout"}, true),
    do: {:error, %Error{kind: :failed, message: "stream load: committed, not visible yet"}}

  defp status(%{"Status" => "Label Already Exists", "ExistingJobStatus" => st}, visible)
       when st in @visible or (st in @finished and not visible),
       do: :ok

  defp status(%{"Status" => "Label Already Exists"}, _visible),
    do: {:error, %Error{kind: :failed, message: "stream load: the label's load is still running"}}

  defp status(r, _visible) do
    msg = Map.get(r, "Message", "")
    filtered = Map.get(r, "NumberFilteredRows", 0)

    kind =
      if (is_integer(filtered) and filtered > 0) or msg =~ @data_error,
        do: :rejected,
        else: :failed

    {:error, %Error{kind: kind, message: "stream load: " <> msg}}
  end
end

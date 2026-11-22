defmodule Ket.ErrorChUnavailableTest do
  # `Ket.Error.ch_unavailable/2`: the catch-all for failed ClickHouse calls logs the real reason once and emits
  # telemetry, without the query, its params or the exit's call payload.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ket.Crashes.Occurrences
  alias Ket.Error

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")

  setup do
    me = self()
    id = "ch-unavailable-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:ket, :ch, :unavailable],
      fn _, m, meta, _ -> send(me, {:ch_unavailable, m, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  test "a ClickHouse error: code and message logged (quoted values redacted), code in details" do
    reason = %Ch.Error{
      code: 60,
      message: "Unknown table expression identifier 'secret_value' (UNKNOWN_TABLE)"
    }

    log =
      capture_log(fn ->
        assert %Error{code: :unavailable, status: 503, message: "analytics store unavailable"} =
                 e = Error.ch_unavailable(Ket.Cohorts, reason)

        assert e.details == %{ch_code: 60}
      end)

    assert log =~ "analytics store unavailable in Ket.Cohorts: ch_error code 60"
    assert log =~ "UNKNOWN_TABLE"
    refute log =~ "secret_value"

    assert_receive {:ch_unavailable, %{count: 1},
                    %{context: Ket.Cohorts, reason: :ch_error, ch_code: 60}}
  end

  test "an exit keeps only its tag: the GenServer call it carried (query, params) is not logged" do
    reason =
      {:exit,
       {:timeout,
        {GenServer, :call, [self(), {:query, "SELECT {p:String}", %{"p" => "pw123"}}, 5000]}}}

    log =
      capture_log(fn ->
        assert %Error{details: %{}} = Error.ch_unavailable("users.read", reason)
      end)

    assert log =~ "analytics store unavailable in users.read: exit: timeout"
    refute log =~ "pw123"
    refute log =~ "SELECT"
    assert_receive {:ch_unavailable, _, %{reason: :exit, ch_code: nil}}
  end

  test "a connection error and an unknown term" do
    log =
      capture_log(fn ->
        Error.ch_unavailable(Ket.Groups, %DBConnection.ConnectionError{
          message: "connection refused"
        })

        Error.ch_unavailable(Ket.Groups, {:weird, "pw123"})
      end)

    assert log =~ "connection: connection refused"
    assert log =~ "other: unexpected reply"
    refute log =~ "pw123"
  end

  test "a real call site: crash occurrences on a missing database log the ClickHouse code" do
    {:ok, conn} = Ch.start_link(hostname: @host, port: 18_123, username: "ket", password: "ket")
    db = "ket_missing_#{Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)}"
    env = Ket.ID.encode("env", <<1::128>>)

    log =
      capture_log(fn ->
        assert {:error, %Error{code: :unavailable, details: %{ch_code: 81}}} =
                 Occurrences.list(env, %{}, conn: conn, database: db)
      end)

    assert log =~ "in Ket.Crashes.Occurrences: ch_error code 81"
    assert_receive {:ch_unavailable, _, %{context: Ket.Crashes.Occurrences, ch_code: 81}}
  end
end

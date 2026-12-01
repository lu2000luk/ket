defmodule Ket.Crashes.ReleaseHealthTest do
  # Release health (06 §2.7.4) on every analytics backend (11 §8, #194): session rows written through
  # Ket.Analytics.insert/3 (ClickHouse fills release_health_daily with its MV, DuckDB's writer with the rollup),
  # read as sketches and exactly; both backends must give the same numbers.
  use Ket.AnalyticsCase

  alias Ket.Crashes.ReleaseHealth
  alias Ket.QueryFixture, as: F

  @cols ~w(env_id release ts session_id client_id user_id status seq errors duration_ms retention_days)

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    now = DateTime.utc_now() |> DateTime.truncate(:millisecond)
    ago = &DateTime.add(now, -&1, :hour)

    # {release, session n, user n, status, hours ago}; session 3 reports twice (ok, then crashed)
    sessions = [
      {"web@1.0", 1, 1, "ok", 1},
      {"web@1.0", 2, 1, "errored", 2},
      {"web@1.0", 3, 2, "ok", 3},
      {"web@1.0", 3, 2, "crashed", 3},
      {"web@1.0", 4, 0, "abnormal", 30},
      {"web@2.0", 5, 3, "ok", 1},
      {"web@2.0", 6, 4, "crashed", 50}
    ]

    rows =
      for {{release, s, u, status, h}, seq} <- Enum.with_index(sessions) do
        [
          F.env(),
          release,
          ago.(h),
          F.uuid(0x500 + s),
          F.uuid(0),
          F.uuid(u),
          status,
          seq,
          0,
          1000,
          365
        ]
      end

    other = [
      [
        F.other_env(),
        "web@1.0",
        now,
        F.uuid(0x599),
        F.uuid(0),
        F.uuid(9),
        "crashed",
        0,
        0,
        1,
        365
      ]
    ]

    F.insert(fx, "release_sessions", @cols, rows ++ other)
    fx
  end

  defp get(fx, params) do
    to = Date.utc_today()

    "env"
    |> Ket.ID.encode(Ecto.UUID.dump!(F.env()))
    |> ReleaseHealth.get(Map.merge(%{from: Date.add(to, -3), to: to}, params),
      conn: fx.r,
      database: fx.db
    )
    |> parity(params)
  end

  test "sketches and exact counts agree; crashed sessions and users, adoption; other envs never leak",
       fx do
    for exact <- [false, true] do
      assert {:ok, %{releases: [v1, v2]}} = get(fx, %{exact: exact})

      assert %{release: "web@1.0", sessions: 4, errored_sessions: 3, abnormal_sessions: 1} = v1
      assert %{crashed_sessions: 1, users: 2, crashed_users: 1} = v1
      assert v1.crash_free_sessions == 0.75 and v1.crash_free_users == 0.5

      assert %{release: "web@2.0", sessions: 2, crashed_sessions: 1, users: 2, crashed_users: 1} =
               v2

      # sessions of the last 24 h: web@1.0 has 3 of 4
      assert_in_delta v1.adoption, 0.75, 1.0e-9
    end
  end

  test "a release filter", fx do
    assert {:ok, %{releases: [%{release: "web@2.0"}]}} = get(fx, %{release: "web@2.0"})
  end
end

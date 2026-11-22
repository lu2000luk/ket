defmodule Ket.Crashes.IssueStateTest do
  # The pure parts of #87: the issue state machine and regression criteria, release ordering, session items to
  # release_sessions rows, the default priority.
  use ExUnit.Case, async: true

  alias Ket.Crashes.{IssueState, Pipeline, Releases, Sessions}

  @now ~U[2026-11-21 10:00:00.000000Z]
  @env "env_01h455vb4pex5vsknk084sn02q"

  defp issue(attrs \\ %{}),
    do:
      Map.merge(
        %{
          status: "unresolved",
          substatus: "new",
          resolution: nil,
          resolved_at: nil,
          last_release: "web@1.4.2",
          assignee_member_id: nil,
          priority_override: nil
        },
        attrs
      )

  defp cmp(a, b), do: Releases.compare(a, b, %{})

  describe "update/3" do
    test "resolve modes" do
      assert {:ok, %{status: "resolved", resolution: %{"mode" => "now"}, resolved_at: @now},
              [{"status", _}]} =
               IssueState.update(issue(), %{status: "resolved"}, @now)

      assert {:ok, %{resolution: %{"mode" => "in_release", "release" => "web@2.0.0"}}, _} =
               IssueState.update(
                 issue(),
                 %{resolution: %{mode: "in_release", release: "web@2.0.0"}},
                 @now
               )

      assert {:error, %{code: :invalid_input}} =
               IssueState.update(issue(), %{resolution: %{mode: "in_release"}}, @now)

      assert {:ok, %{resolution: %{"mode" => "in_next_release", "release" => "web@1.4.2"}}, _} =
               IssueState.update(issue(), %{resolution: %{mode: "in_next_release"}}, @now)

      # no release known: resolved now
      assert {:ok, %{resolution: %{"mode" => "now"}}, _} =
               IssueState.update(
                 issue(%{last_release: nil}),
                 %{resolution: %{mode: "in_next_release"}},
                 @now
               )
    end

    test "ignore modes and unresolve" do
      assert {:ok, %{status: "ignored", ignore_condition: %{"mode" => "forever"}}, _} =
               IssueState.update(issue(), %{status: "ignored"}, @now)

      assert {:ok,
              %{ignore_condition: %{"mode" => "until_users", "count" => 5, "window_s" => 3600}},
              _} =
               IssueState.update(
                 issue(),
                 %{ignore: %{mode: "until_users", count: 5, window_s: 3600}},
                 @now
               )

      assert {:error, _} =
               IssueState.update(issue(), %{ignore: %{mode: "until_count", count: 0}}, @now)

      assert {:error, _} =
               IssueState.update(
                 issue(),
                 %{ignore: %{mode: "until_date", until: ~U[2020-01-01 00:00:00Z]}},
                 @now
               )

      assert {:ok, %{ignore_condition: %{"mode" => "until_date"}}, _} =
               IssueState.update(
                 issue(),
                 %{ignore: %{mode: "until_date", until: "2027-01-01T00:00:00Z"}},
                 @now
               )

      assert {:ok, %{status: "unresolved", substatus: "ongoing", resolution: nil}, _} =
               IssueState.update(
                 issue(%{status: "resolved", substatus: "regressed"}),
                 %{status: "unresolved"},
                 @now
               )
    end

    test "assignment and priority override record activities only when they change" do
      assert {:ok, %{}, []} = IssueState.update(issue(), %{priority_override: nil}, @now)

      assert {:ok, %{priority_override: 5, assignee_member_id: "mem_x"},
              [{"assign", _}, {"priority", _}]} =
               IssueState.update(
                 issue(),
                 %{priority_override: 5, assignee_member_id: "mem_x"},
                 @now
               )

      assert {:error, _} = IssueState.update(issue(), %{priority_override: 9}, @now)
    end
  end

  describe "regression/3" do
    defp seen(ts, releases), do: %{last_ts: ts, last_release: "web@1.4.3", releases: releases}

    test "resolved now: after the 60 s grace" do
      i = issue(%{status: "resolved", resolution: %{"mode" => "now"}, resolved_at: @now})
      assert IssueState.regression(i, seen(DateTime.add(@now, 59), %{}), &cmp/2) == nil

      assert {"web@1.4.3", _} =
               IssueState.regression(i, seen(DateTime.add(@now, 61), %{}), &cmp/2)

      assert IssueState.regression(issue(), seen(DateTime.add(@now, 61), %{}), &cmp/2) == nil
    end

    test "in a release: only newer releases after the resolve" do
      i =
        issue(%{
          status: "resolved",
          resolution: %{"mode" => "in_release", "release" => "web@1.4.3"},
          resolved_at: @now
        })

      later = DateTime.add(@now, 10)

      assert IssueState.regression(
               i,
               seen(later, %{"web@1.4.3" => later, "web@1.4.0" => later}),
               &cmp/2
             ) == nil

      assert IssueState.regression(
               i,
               seen(later, %{"web@1.5.0" => DateTime.add(@now, -10)}),
               &cmp/2
             ) == nil

      assert {"web@1.10.0", _} =
               IssueState.regression(i, seen(later, %{"web@1.10.0" => later}), &cmp/2)
    end
  end

  test "release ordering: semver, else first seen" do
    assert Releases.compare("web@1.10.0", "web@1.9.9", %{}) == :gt
    assert Releases.compare("1.2", "1.2.0", %{}) == :eq
    assert Releases.compare("2.0.0-beta.1", "2.0.0", %{}) == :lt
    assert Releases.compare("abc", "abc", %{}) == :eq

    seen = %{"blue" => ~U[2026-01-02 00:00:00Z], "green" => ~U[2026-01-01 00:00:00Z]}
    assert Releases.compare("blue", "green", seen) == :gt
    assert Releases.compare("unknown", "green", seen) == :lt

    assert Releases.semver_sort("web@1.2.3") == "00000001.00000002.00000003~"
    assert Releases.semver_sort("1.2.3-rc.1") < Releases.semver_sort("1.2.3")
    assert Releases.semver_sort("nightly") == nil
  end

  test "session items to release_sessions rows" do
    received = DateTime.to_unix(~U[2026-11-21 20:00:00Z], :millisecond)

    sentry = %{
      type: "session",
      payload:
        ~s({"sid":"b476b776ef1b4d72aba498be84f70c11","started":"2026-11-21T19:58:38.727Z","timestamp":"2026-11-21T19:58:38.750Z","status":"ok","errors":1,"did":"u_123","duration":0.5,"attrs":{"release":"app@1.2.3"}})
    }

    ket = %{
      type: "ket.session",
      payload:
        ~s({"sid":"s-1","status":"crashed","seq":2,"started":#{received - 1000},"duration_ms":900,"release":"app@1.2.4"})
    }

    agg = %{
      type: "sessions",
      payload:
        ~s({"aggregates":[{"started":"2026-11-21T19:58:00.000Z","exited":2,"crashed":1}],"attrs":{"release":"app@1.2.3"}})
    }

    bad = %{type: "session", payload: ~s({"status":"ok"})}

    {entries, dropped, releases} = Sessions.entries(@env, [sentry, ket, agg, bad], received, true)
    rows = Enum.map(entries, fn {:crash_session, r} -> r end)

    assert dropped == 1
    assert [s, k | aggs] = rows
    assert s.status == 3 and s.errors == 1 and s.duration_ms == 500 and s.release == "app@1.2.3"
    assert s.session_id == Base.decode16!("B476B776EF1B4D72ABA498BE84F70C11")
    refute s.user_id == <<0::128>>
    assert k.status == 5 and k.seq == 2 and k.duration_ms == 900 and k.user_id == <<0::128>>
    assert Enum.map(aggs, & &1.status) == [2, 2, 5]
    assert aggs |> Enum.map(& &1.session_id) |> Enum.uniq() |> length() == 3
    assert Map.keys(releases) == ["app@1.2.3", "app@1.2.4"]

    # without consent to identifiers no user; a huge aggregate count is bounded
    {[{:crash_session, s2}], 0, _} = Sessions.entries(@env, [sentry], received, false)
    assert s2.user_id == <<0::128>>

    huge = %{
      agg
      | payload: ~s({"aggregates":[{"started":"2026-11-21T19:58:00.000Z","exited":1000000000}]})
    }

    {rows, dropped, _} = Sessions.entries(@env, [huge], received, true)
    assert length(rows) == 1000 and dropped == 1_000_000_000 - 1000
  end

  test "the session row budget is per envelope, not per item" do
    received = DateTime.to_unix(~U[2026-11-21 20:00:00Z], :millisecond)

    items =
      for i <- 1..100,
          do: %{
            type: "sessions",
            payload:
              ~s({"attrs":{"release":"r#{i}"},"aggregates":[{"started":"2026-11-21T19:58:00.000Z","exited":1000}]})
          }

    {rows, dropped, _} = Sessions.entries(@env, items, received, true)
    assert length(rows) == 1000 and dropped == 99
  end

  test "default priority" do
    assert Pipeline.default_priority(%{
             "level" => "fatal",
             "handled" => true,
             "platform" => "node"
           }) == 4

    assert Pipeline.default_priority(%{
             "level" => "error",
             "handled" => false,
             "platform" => "javascript"
           }) == 3

    assert Pipeline.default_priority(%{
             "level" => "error",
             "handled" => true,
             "platform" => "python"
           }) == 2

    assert Pipeline.default_priority(%{"level" => "warning", "handled" => true}) == 1
  end
end

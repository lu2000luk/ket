defmodule Ket.Scripts.RenderE2ETest do
  # The render worker for real (15 §6.3): priv/runtime/render/render.js on a sandbox workerd process, no bridge
  # context. Needs workerd (the dev image has it; excluded otherwise).
  use ExUnit.Case, async: false

  @moduletag :workerd

  alias Ket.Scripts.Render
  alias Ket.Scripts.Runtime

  @jan1 1_767_225_600

  setup do
    dir = Path.join(System.tmp_dir!(), "ket-render-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf(dir) end)
    me = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :scripts, :proc, :ready],
      fn _, _, _, _ -> send(me, :proc_ready) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    env =
      Map.merge(
        %{
          "KET_WORKERD_PROCS" => "1",
          "KET_SCRIPTS_SANDBOX_PROCS" => "1",
          "KET_WORKERD_MODE" => "nocgroup"
        },
        Map.take(System.get_env(), ["KET_WORKERD_BIN"])
      )

    {:ok, boot} = Ket.Config.from_env(env)
    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
    for _ <- 1..2, do: assert_receive(:proc_ready, 10_000)
    :ok
  end

  defp point(i, v), do: %{bucket: "", ts: @jan1 + i * 86_400, value: v}

  test "an insight result: the shaped table and an SVG chart, light and dark" do
    result = %{
      kind: "trends",
      interval: "day",
      timezone: "UTC",
      series: [
        %{
          series: 0,
          label: "pageview",
          event: "pageview",
          math: "total",
          breakdown: "Chrome",
          total: 6,
          data: [point(0, 1), point(1, 2), point(2, 3)]
        }
      ],
      formula: nil,
      compare: nil,
      meta: %{}
    }

    input = %{
      source: :insight,
      result: result,
      viz: %{type: "bar"},
      timezone: "UTC",
      width: 640,
      height: 320
    }

    assert {:ok, %{"table" => table, "svg" => svg}} = Render.render(input)

    assert %{
             "columns" => [
               %{"name" => "Time", "type" => "time"},
               %{"name" => "pageview · Chrome"}
             ]
           } = table

    assert table["rows"] == [[@jan1, 1], [@jan1 + 86_400, 2], [@jan1 + 2 * 86_400, 3]]
    assert svg =~ ~r/\A<svg[^>]* width="640"/
    assert svg =~ "Jan 1, 2026"

    assert {:ok, %{"svg" => dark}} =
             Render.render(Map.merge(input, %{theme: "dark", want: [:svg]}))

    assert dark != svg
  end

  test "a SQL result drawn as a pie; a table viz draws nothing; bad input is render_failed" do
    sql = %{
      columns: [%{name: "browser", type: "String"}, %{name: "n", type: "UInt64"}],
      rows: [["Chrome", "5"], ["Firefox", "2"]],
      sql: "",
      meta: %{}
    }

    assert {:ok, %{"svg" => svg, "table" => %{"rows" => [["Chrome", 5], ["Firefox", 2]]}}} =
             Render.render(%{
               source: :sql,
               result: sql,
               viz: %{type: "pie", x: "browser", y: ["n"]}
             })

    assert svg =~ "Firefox"

    assert {:ok, %{"svg" => nil}} =
             Render.render(%{source: :sql, result: sql, viz: %{type: "table"}, want: [:svg]})

    assert {:error, %Ket.Error{code: :render_failed}} =
             Render.render(%{source: :nope, result: %{}})
  end

  test "while the sandbox process restarts a render is script_unavailable, never runs on the default pool" do
    sql = %{columns: [%{name: "n", type: "UInt64"}], rows: [["1"]], sql: "", meta: %{}}
    # the watchdog killed the only sandbox process: its row stays, not :ready, until it is back up
    :ets.update_element(:ket_wd_procs, {:sandbox, 0}, {5, :starting})

    assert {:error, %Ket.Error{code: :script_unavailable}} =
             Render.render(%{source: :sql, result: sql, want: [:table]})

    assert [{_, _, _, _, :ready, 0}] = :ets.lookup(:ket_wd_procs, {:default, 0})
    :ets.update_element(:ket_wd_procs, {:sandbox, 0}, {5, :ready})
    assert {:ok, %{"table" => _}} = Render.render(%{source: :sql, result: sql, want: [:table]})
  end
end

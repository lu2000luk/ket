defmodule Ket.Scripts.TestCases do
  @moduledoc """
  A script version against many cases at once (07 §5.9 step 4, Op `scripts.test_cases`): every case is one
  `Ket.Scripts.Replay` invocation on the sandbox pool (writes captured as would-do, never applied), and the result
  is the summary the agent and the dashboard read: counts by outcome, wall time percentiles, effects and would-do
  writes grouped with samples, the version's pinned npm imports and at most 20 failures.

  Cases (`cases.source`):

    * `sample`: up to `n` (default 20, at most 200) stored events of the hook's event since `since` (default 7 days
      ago), each replayed with its ctx rebuilt from the event (`events.trigger` hooks only);
    * `recorded_invocations`: up to `n` captured invocations (of `deployment_id`, else of the hook), each ctx
      replayed exactly; the summary counts how many reproduced the captured output;
    * `fixtures`: `ctx`, a list of hand-written ctx objects (at most 200).

  The version is `version_id` (any ready version of the project, deployed or not: its manifest's capabilities
  apply), `version_key`, or the deployed handler of `hook` (`script`, `canary`). `hook` defaults to the version's
  only hook. Outcomes: `ok` passes, `timeout` is timed out, a case the harness could not build (its event is gone)
  is skipped, every other status is an error.
  """
  alias Ket.Error
  alias Ket.Scripts.{Capabilities, Dispatch, External, HookCatalog, Replay, Store, Version}
  alias Ket.Scripts.Observe.Read

  @max_cases 200
  @default_n 20
  @max_failures 20
  @samples 3
  @week_ms 7 * 86_400_000
  # one Op call runs at most this long; later cases come back skipped
  @budget_ms 60_000

  @doc "Runs the cases of `input` in the environment `target`. See the moduledoc."
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def run(target, input, opts \\ []) do
    with {:ok, version} <- version(target, input),
         {:ok, hook} <- hook(input, version),
         :ok <- dry(target, hook, input, version),
         {:ok, cases} <- cases(target, hook, input[:cases] || %{}, opts) do
      common =
        input
        |> Map.take([
          :bridge,
          :mocks,
          :deadline_ms,
          :mask_pii,
          :script,
          :canary,
          :live_read_undeployed
        ])
        |> Map.merge(Map.take(version, [:version_key, :capabilities]))
        |> Map.put(:hook, hook)

      stop = System.monotonic_time(:millisecond) + (opts[:budget_ms] || @budget_ms)

      runs =
        for {ref, base} <- cases, do: {ref, run_case(target, Map.merge(common, base), stop, opts)}

      {:ok, summary(version, hook, input[:cases][:source], runs)}
    end
  end

  # 12 §5: an external script has no dry run, every case would call its integration
  defp dry(target, hook, input, version) do
    deployed =
      for h <- Dispatch.handlers(target.env_id, hook),
          version[:version_id] == nil and input[:script] in [nil, h.script],
          do: h.stable[:runtime]

    if version[:external] || match?([:external | _], deployed),
      do:
        {:error,
         Error.new(
           :invalid_input,
           "an external script has no dry run: test it with scripts.test, one call at a time"
         )},
      else: :ok
  end

  defp run_case(target, input, stop, opts) do
    if System.monotonic_time(:millisecond) < stop,
      do: Replay.run(target, input, opts),
      else: {:error, Error.new(:request_timeout, "not run: the call's 60 s budget ran out")}
  end

  # --- the version ------------------------------------------------------------------------------------------------

  defp version(target, %{version_id: id}) when is_binary(id) do
    with {:ok, v} <- Store.get_version(target.project_id, id) do
      case v.status do
        :ready ->
          {:ok,
           %{
             version_id: v.id,
             version_key: Version.version_key(v, target.env_id),
             capabilities: Capabilities.grants((v.manifest || %{})["capabilities"]),
             hooks: for(%{"id" => h} <- (v.manifest || %{})["hooks"] || [], do: h),
             deps: v.deps || %{},
             external: External.version?(v)
           }}

        s ->
          {:error,
           Error.new(:invalid_input, "version #{id} is #{s}; test a ready version", %{status: s})}
      end
    end
  end

  # the key's version must be one of this project's: its capabilities and hooks come from the manifest
  defp version(target, %{version_key: key}) when is_binary(key) do
    with {:ok, v} <- version(target, %{version_id: key |> String.split(":") |> hd()}),
         do: {:ok, %{v | version_key: key}}
  end

  # the deployed handler of the hook: Replay picks it
  defp version(_target, _input), do: {:ok, %{version_id: nil, hooks: [], deps: %{}}}

  defp hook(%{hook: h}, _v) when is_binary(h), do: {:ok, h}
  defp hook(_input, %{hooks: [h]}), do: {:ok, h}

  defp hook(_input, %{hooks: [_ | _] = hs}),
    do:
      {:error,
       Error.new(:invalid_input, "the version registers several hooks; pick one with hook", %{
         hooks: hs
       })}

  defp hook(_input, _v), do: {:error, Error.new(:invalid_input, "hook is required")}

  # --- the cases --------------------------------------------------------------------------------------------------

  defp cases(_target, _hook, %{source: "fixtures"} = c, _opts) do
    case c[:ctx] do
      [_ | _] = list when length(list) <= @max_cases ->
        {:ok,
         list
         |> Enum.with_index()
         |> Enum.map(fn {ctx, i} -> {"fixture:#{i}", %{fixture: plain(ctx)}} end)}

      _ ->
        {:error,
         Error.new(:invalid_input, "fixtures need ctx: a list of 1 to #{@max_cases} ctx objects")}
    end
  end

  defp cases(target, hook, %{source: "sample"} = c, opts) do
    with {:ok, name} <- event_name(hook) do
      since = since(c[:since])

      case Read.sample_events(target.env_id, name, since, n(c), opts) do
        {:ok, []} ->
          {:error,
           Error.new(:not_found, "no #{name} events in this environment to sample", %{
             event: name,
             since: DateTime.to_iso8601(DateTime.from_unix!(since, :millisecond))
           })}

        {:ok, ids} ->
          {:ok, for(id <- ids, do: {"event:" <> id, %{from: %{event_id: id}}})}

        error ->
          error
      end
    end
  end

  defp cases(target, hook, %{source: "recorded_invocations"} = c, opts) do
    filters =
      if is_binary(c[:deployment_id]),
        do: %{deployment_id: c[:deployment_id]},
        else: %{hook: hook}

    case Read.invocations(target.env_id, Map.merge(filters, %{captured: true, limit: n(c)}), opts) do
      {:ok, %{invocations: []}} ->
        {:error,
         Error.new(
           :not_found,
           "no captured invocations to replay (failures and a sample of ok invocations outside production are captured)"
         )}

      {:ok, %{invocations: rows}} ->
        {:ok, for(r <- rows, do: {"invocation:" <> r.inv_id, %{from: %{inv_id: r.inv_id}}})}

      error ->
        error
    end
  end

  defp cases(_target, _hook, _cases, _opts),
    do:
      {:error,
       Error.new(:invalid_input, "cases.source must be sample, recorded_invocations or fixtures")}

  defp event_name(hook) do
    case HookCatalog.parse_id(hook) do
      {:ok, %{family: "events.trigger", key: name}} when is_binary(name) ->
        {:ok, name}

      {:ok, _} ->
        # shortcut: only event hooks rebuild ctx from history; crash/AI ctx reconstruction would add a sampler each
        {:error,
         Error.new(
           :invalid_input,
           "sample cases need an events.trigger hook; use recorded_invocations or fixtures for #{hook}"
         )}

      {:error, _} = e ->
        e
    end
  end

  defp since(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  defp since(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, at, _} -> DateTime.to_unix(at, :millisecond)
      _ -> since(nil)
    end
  end

  defp since(_), do: System.os_time(:millisecond) - @week_ms

  defp n(c), do: c[:n] |> Kernel.||(@default_n) |> min(@max_cases) |> max(1)

  defp plain(m), do: m |> Jason.encode!() |> Jason.decode!()

  # --- the summary ------------------------------------------------------------------------------------------------

  defp summary(version, hook, source, runs) do
    outs = for {ref, {:ok, out}} <- runs, do: {ref, out}
    skipped = for {ref, {:error, %Error{} = e}} <- runs, do: {ref, e}
    count = fn pred -> Enum.count(outs, fn {_, o} -> pred.(o.status) end) end
    walls = outs |> Enum.map(fn {_, o} -> o.wall_us end) |> Enum.sort()

    %{
      version_id: version.version_id || first_scv(outs),
      version_key: version[:version_key] || first_key(outs),
      hook: hook,
      source: source,
      cases: length(runs),
      passed: count.(&(&1 == "ok")),
      errored: count.(&(&1 not in ["ok", "timeout"])),
      timed_out: count.(&(&1 == "timeout")),
      skipped: length(skipped),
      reproduced:
        if(source == "recorded_invocations",
          do: Enum.count(outs, fn {_, o} -> match?(%{reproduced: true}, o[:matches]) end),
          else: nil
        ),
      wall_us: %{p50: pct(walls, 0.5), p99: pct(walls, 0.99), max: List.last(walls) || 0},
      effects: group(Enum.flat_map(outs, fn {_, o} -> o.effects end), &field(&1, "t")),
      would_do: group(Enum.flat_map(outs, fn {_, o} -> o.would_do end), &field(&1, "op")),
      imports:
        for(
          {pkg, %{} = d} <- Enum.sort(version.deps),
          do: %{package: pkg, version: d["version"], range: d["range"]}
        ),
      failures: failures(outs, skipped),
      results:
        Enum.map(outs, fn {ref, o} -> %{case_ref: ref, status: o.status, wall_us: o.wall_us} end) ++
          Enum.map(skipped, fn {ref, _} -> %{case_ref: ref, status: "skipped", wall_us: 0} end)
    }
  end

  defp failures(outs, skipped) do
    failed =
      for {ref, o} <- outs, o.status != "ok" do
        %{
          case_ref: ref,
          status: o.status,
          error: o.error,
          logs: o.logs |> Enum.take(-10) |> Enum.map(&log_line/1)
        }
      end

    harness =
      for {ref, e} <- skipped,
          do: %{
            case_ref: ref,
            status: "skipped",
            error: %{name: Atom.to_string(e.code), message: e.message},
            logs: []
          }

    Enum.take(failed ++ harness, @max_failures)
  end

  defp log_line(%{} = l), do: to_string(l["msg"] || l[:msg] || l["message"] || "")
  defp log_line(l), do: to_string(l)

  defp group(items, key) do
    items
    |> Enum.group_by(key)
    |> Enum.sort_by(fn {k, v} -> {-length(v), to_string(k)} end)
    |> Enum.map(fn {k, v} ->
      %{kind: to_string(k), count: length(v), sample: Enum.take(v, @samples)}
    end)
  end

  defp field(%{} = m, k), do: m[k] || m[String.to_existing_atom(k)]
  defp field(_m, _k), do: nil

  defp pct([], _p), do: 0
  defp pct(sorted, p), do: Enum.at(sorted, min(length(sorted) - 1, trunc(p * length(sorted))))

  defp first_key([{_, o} | _]), do: o.version_key
  defp first_key([]), do: nil
  defp first_scv([{_, o} | _]), do: o.version_key |> to_string() |> String.split(":") |> hd()
  defp first_scv([]), do: nil
end

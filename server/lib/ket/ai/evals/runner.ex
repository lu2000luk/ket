defmodule Ket.AI.Evals.Runner do
  @moduledoc """
  Runs evals (04 §15.3, #168).

  `run/1` (job `Ket.AI.Jobs.EvalRun`, queue `ai_async`): every (item, subject) pair of the run, in batches of 4
  scored concurrently. A subject call is `Ket.AI.Playground.complete/6` (non-streamed, `origin ket_feature`,
  `purpose eval`, counted in spend); a prompt subject renders the version with the item's `variables`, then its
  extra `messages`, the version's params under the run's. Before each pair its worst-case cost (catalog prices:
  input bytes / 4, `max_tokens` or 1024 output tokens, plus every `llm_judge` call) is reserved against
  `cost_cap_micros`; a pair that would pass the cap stops the run as `capped`, so the run's cost never passes it
  where prices are known (a model without a catalog price counts its reported cost only, after the call). The run
  row is updated after each batch (`items_done`, `cost_micros`), a `canceled` run stops before the next batch, and
  the result rows go to ClickHouse (`Ket.AI.Evals.Results`) per batch.

  `online/1` (job `Ket.AI.Jobs.OnlineEval`): one sampled live request scored by the online eval's evaluators; rows
  with `online_eval_id` and the request id.
  """
  import Ecto.Query

  alias Ket.AI.{
    EvalItem,
    EvalRun,
    Evals,
    OnlineEval,
    Playground,
    Prompts,
    PromptVersion,
    Snapshot
  }

  alias Ket.AI.Evals.{Results, Scorer}
  alias Ket.Repo

  @batch 4
  @default_out_tokens 1024
  @call_timeout_ms 120_000

  @doc "Runs eval run `run_id` to its end (a run that is not `queued` is left alone)."
  @spec run(String.t()) :: :ok
  def run(run_id) do
    case Repo.get(EvalRun, run_id) do
      %EvalRun{status: :queued} = r ->
        r = r |> Ecto.Changeset.change(status: :running, started_at: now()) |> Repo.update!()

        try do
          execute(r)
        rescue
          e -> finish(r, %{status: :failed, error: Exception.message(e)})
        end

        :ok

      _ ->
        :ok
    end
  end

  defp execute(r) do
    snap = Snapshot.get(r.env_id)
    target = %{org_id: org_id(r.project_id), project_id: r.project_id, env_id: r.env_id}
    evaluators = Evals.evaluators_by_id(r.evaluator_ids)

    case subjects(r) do
      {:ok, subjects} ->
        items =
          from(i in EvalItem,
            where: i.dataset_id == ^r.dataset_id,
            order_by: [asc: i.id],
            limit: ^(r.max_items || Evals.max_run_items())
          )
          |> Repo.all()

        pairs = for i <- items, s <- subjects, do: {i, s}
        ctx = %{run: r, snap: snap, target: target, evaluators: evaluators}

        r =
          r
          |> Ecto.Changeset.change(items_total: length(pairs))
          |> Repo.update!()

        st = %{spent: 0, done: 0, summary: %{}, status: :completed, error: nil}
        st = batches(pairs, ctx, st)

        finish(r, %{
          status: st.status,
          summary: st.summary,
          error: st.error,
          cost_micros: st.spent,
          items_done: st.done
        })

      {:error, msg} ->
        finish(r, %{status: :failed, error: msg})
    end
  end

  defp batches([], _ctx, st), do: st

  defp batches(pairs, ctx, st) do
    if canceled?(ctx.run.id) do
      %{st | status: :canceled}
    else
      {batch, rest} = Enum.split(pairs, @batch)
      fit = fit(batch, ctx, st.spent)

      outs =
        fit
        |> Task.async_stream(&pair(&1, ctx),
          max_concurrency: @batch,
          timeout: @call_timeout_ms * 3,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(fit)
        |> Enum.map(fn
          {{:ok, out}, _} -> out
          {{:exit, _}, {item, s}} -> timed_out(item, s, ctx)
        end)

      cost = outs |> Enum.map(& &1.cost) |> Enum.sum()

      st = %{
        st
        | spent: st.spent + cost,
          done: st.done + length(outs),
          summary: summarize(st.summary, outs)
      }

      st =
        case Results.write(Enum.flat_map(outs, & &1.rows)) do
          :ok -> st
          {:error, _} -> %{st | error: "some result rows could not be written to ClickHouse"}
        end

      from(x in EvalRun, where: x.id == ^ctx.run.id)
      |> Repo.update_all(set: [items_done: st.done, cost_micros: st.spent, updated_at: now()])

      # a pair that did not fit, or (models without catalog prices) reported costs reached the cap
      if length(fit) < length(batch) or (rest != [] and over?(st, ctx)),
        do: %{st | status: :capped},
        else: batches(rest, ctx, st)
    end
  end

  # the pairs of the batch whose worst-case cost still fits under the cap, in order
  defp fit(batch, ctx, spent) do
    cap = ctx.run.cost_cap_micros

    {fit, _total, _stop} =
      Enum.reduce(batch, {[], 0, false}, fn
        _p, {acc, total, true} ->
          {acc, total, true}

        p, {acc, total, false} ->
          est = estimate(p, ctx)

          if spent + total + est <= cap and spent < cap,
            do: {[p | acc], total + est, false},
            else: {acc, total, true}
      end)

    Enum.reverse(fit)
  end

  defp over?(st, ctx), do: st.spent >= ctx.run.cost_cap_micros

  # conservative: request bytes / 3 input tokens (providers count about / 4), the output cap in full
  defp estimate({item, s}, ctx) do
    msgs =
      case messages(item, s) do
        {:ok, ms} -> ms
        {:error, _} -> []
      end

    params = Map.merge(s.params, ctx.run.params)

    in_bytes =
      byte_size(Jason.encode!(Map.merge(params, %{"model" => s.model, "messages" => msgs})))

    out = params["max_tokens"] || params["max_completion_tokens"] || @default_out_tokens
    out = if is_integer(out) and out > 0, do: out, else: @default_out_tokens
    call = Scorer.estimate_call(ctx.snap, s.model, div(in_bytes, 3) + 16, out)
    judge_bytes = in_bytes + byte_size(item.expected || "") + out * 4

    call + Enum.sum(Enum.map(ctx.evaluators, &Scorer.estimate(&1, ctx.snap, judge_bytes)))
  end

  defp pair({item, s} = p, ctx) do
    pair!(p, ctx)
  rescue
    e ->
      out(
        item,
        s,
        ctx,
        for(
          ev <- ctx.evaluators,
          do: {ev, no_score("the item failed: " <> Exception.message(e))}
        ),
        nil,
        0,
        nil
      )
  end

  defp pair!({item, s}, ctx) do
    r = ctx.run

    case messages(item, s) do
      {:ok, msgs} ->
        params = Map.merge(s.params, r.params)

        res =
          Playground.complete(ctx.snap, ctx.target, s.model, msgs, params,
            timeout_ms: @call_timeout_ms,
            purpose: "eval",
            meta: %{eval_run_id: r.id, eval_item_id: item.id}
          )

        call_cost = call_cost(ctx.snap, res)

        subject = %{
          output: res.text || "",
          expected: item.expected,
          input: item.input,
          input_text: input_text(msgs),
          metadata: item.metadata
        }

        sctx = %{
          env_id: r.env_id,
          snap: ctx.snap,
          run_id: r.id,
          item_id: item.id,
          request_id: nil,
          subject: s.label
        }

        scores =
          for e <- ctx.evaluators do
            if res.ok,
              do: {e, Scorer.score(e, subject, sctx)},
              else: {e, failed_call(res)}
          end

        out(item, s, ctx, scores, res.text, call_cost, res.latency_ms)

      {:error, msg} ->
        out(item, s, ctx, for(e <- ctx.evaluators, do: {e, no_score(msg)}), nil, 0, nil)
    end
  end

  defp timed_out(item, s, ctx),
    do:
      out(
        item,
        s,
        ctx,
        for(e <- ctx.evaluators, do: {e, no_score("the item timed out")}),
        nil,
        0,
        nil
      )

  defp out(item, s, ctx, scores, text, call_cost, latency) do
    eval_cost = scores |> Enum.map(fn {_, sc} -> sc.cost_micros end) |> Enum.sum()

    rows =
      for {e, sc} <- scores do
        %{
          env_id: ctx.run.env_id,
          run_id: ctx.run.id,
          item_id: item.id,
          subject: s.label,
          subject_index: s.index,
          evaluator_id: e.id,
          evaluator_kind: e.kind,
          score: sc.score,
          passed: sc.passed,
          reason: sc.reason,
          error: sc.error,
          output: text || "",
          subject_cost_micros: call_cost,
          eval_cost_micros: sc.cost_micros,
          latency_ms: latency
        }
      end

    %{index: s.index, scores: scores, cost: call_cost + eval_cost, rows: rows}
  end

  defp failed_call(res),
    do:
      no_score(
        "the subject call failed: " <>
          ((res.error && res.error.message) || "status #{res.status}")
      )

  defp no_score(msg), do: %{score: nil, passed: nil, reason: "", cost_micros: 0, error: msg}

  defp messages(item, %{version: nil}) do
    case item.input["messages"] do
      [_ | _] = ms -> {:ok, ms}
      _ -> {:error, "the item has no messages for a model subject"}
    end
  end

  defp messages(item, %{version: v}) do
    case Prompts.messages(v, item.input["variables"] || %{}) do
      {:ok, ms} -> {:ok, ms ++ (item.input["messages"] || [])}
      {:error, e} -> {:error, e.message}
    end
  end

  defp input_text(msgs) do
    Enum.map_join(msgs, "\n", fn m ->
      c =
        case m["content"] do
          s when is_binary(s) -> s
          parts when is_list(parts) -> Enum.map_join(parts, "\n", &(&1["text"] || ""))
          _ -> ""
        end

      "#{m["role"]}: #{c}"
    end)
  end

  defp call_cost(_snap, %{cost_micros: c}) when is_integer(c), do: c

  defp call_cost(snap, %{provider_id: pid, upstream_model: m, usage: %{} = u})
       when is_binary(pid) do
    case Enum.find(Map.values(snap.providers), &(&1.id == pid)) do
      nil ->
        0

      p ->
        data =
          with %{data: d} <- Ket.AI.Catalog.entry(p, m, Map.get(snap, :overrides, %{})), do: d

        {c, _} = Ket.AI.Catalog.cost(data, u)
        c
    end
  end

  defp call_cost(_snap, _res), do: 0

  # %{"<subject index>" => %{"<evaluator id>" => %{count, scored, passed, mean}}}
  defp summarize(summary, outs) do
    Enum.reduce(outs, summary, fn o, acc ->
      Enum.reduce(o.scores, acc, fn {e, sc}, acc ->
        key = Integer.to_string(o.index)

        cur =
          get_in(acc, [key, e.id]) || %{"count" => 0, "scored" => 0, "passed" => 0, "sum" => 0.0}

        cur = %{
          cur
          | "count" => cur["count"] + 1,
            "scored" => cur["scored"] + if(sc.score == nil, do: 0, else: 1),
            "passed" => cur["passed"] + if(sc.passed == true, do: 1, else: 0),
            "sum" => cur["sum"] + (sc.score || 0.0)
        }

        Map.update(acc, key, %{e.id => cur}, &Map.put(&1, e.id, cur))
      end)
    end)
  end

  defp finish(r, fields) do
    summary =
      for {si, by_e} <- Map.get(fields, :summary, %{}), into: %{} do
        {si,
         for {eid, c} <- by_e, into: %{} do
           {eid,
            %{
              "count" => c["count"],
              "scored" => c["scored"],
              "passed" => c["passed"],
              "mean" => if(c["scored"] > 0, do: Float.round(c["sum"] / c["scored"], 4))
            }}
         end}
      end

    # a cancel that lands while the last batch runs wins
    status = if canceled?(r.id), do: :canceled, else: fields.status

    from(x in EvalRun, where: x.id == ^r.id)
    |> Repo.update_all(
      set:
        [
          status: status,
          summary: summary,
          error: fields[:error],
          finished_at: now(),
          updated_at: now()
        ] ++
          Enum.filter(Map.take(fields, [:cost_micros, :items_done]) |> Map.to_list(), fn {_, v} ->
            v != nil
          end)
    )

    :ok
  end

  defp canceled?(id),
    do: Repo.one(from(x in EvalRun, where: x.id == ^id, select: x.status)) == :canceled

  # the run's subjects with index, label, model and (prompt) version, or why one no longer resolves
  defp subjects(r) do
    r.subjects
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {s, i}, {:ok, acc} ->
      case subject(r, s, i) do
        {:ok, s} -> {:cont, {:ok, [s | acc]}}
        {:error, msg} -> {:halt, {:error, msg}}
      end
    end)
    |> case do
      {:ok, ss} -> {:ok, Enum.reverse(ss)}
      e -> e
    end
  end

  defp subject(_r, %{"prompt" => slug} = s, i) do
    case Repo.get(PromptVersion, s["version_id"]) do
      %PromptVersion{} = v ->
        {:ok,
         %{
           index: i,
           label: "ket/prompt:#{slug}@v#{v.number}",
           model: s["model"] || v.model,
           version: v,
           params: v.params || %{}
         }}

      nil ->
        {:error, "subject #{i}: prompt #{slug}'s version is gone"}
    end
  end

  defp subject(_r, %{"model" => m}, i),
    do: {:ok, %{index: i, label: m, model: m, version: nil, params: %{}}}

  # --- online -----------------------------------------------------------------------------------------------------

  @doc "Scores one sampled request of an online eval (job args of `Ket.AI.Evals.enqueue_online/2`)."
  @spec online(map()) :: :ok
  def online(%{"online_eval_id" => id, "env_id" => env_id} = a) do
    case Repo.get_by(OnlineEval, id: id, env_id: env_id) do
      %OnlineEval{enabled: true} = o ->
        snap = Snapshot.get(env_id)
        evaluators = Evals.evaluators_by_id(o.evaluator_ids)

        subject = %{
          output: a["output"] || "",
          expected: nil,
          input: %{},
          input_text: a["input"] || "",
          metadata: %{"model" => a["model"]}
        }

        sctx = %{
          env_id: env_id,
          snap: snap,
          online_eval_id: id,
          request_id: a["request_id"],
          subject: a["model"]
        }

        rows =
          for e <- evaluators do
            sc = Scorer.score(e, subject, sctx)

            %{
              env_id: env_id,
              online_eval_id: id,
              request_id: a["request_id"] || "",
              subject: a["model"] || "",
              evaluator_id: e.id,
              evaluator_kind: e.kind,
              score: sc.score,
              passed: sc.passed,
              reason: sc.reason,
              error: sc.error,
              output: a["output"] || "",
              eval_cost_micros: sc.cost_micros
            }
          end

        _ = Results.write(rows)
        :ok

      _ ->
        :ok
    end
  end

  defp org_id(project_id) do
    case Ket.Tenancy.get_project(project_id) do
      %{org_id: o} -> o
      _ -> nil
    end
  end

  defp now, do: DateTime.utc_now()
end

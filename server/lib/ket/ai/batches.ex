defmodule Ket.AI.Batches do
  @moduledoc """
  The AI Batch API (04 §25.6, #166), in OpenAI's Batch shape at `/ai/v1/batches` and as the `ai_batches.*` Ops.

    * Submit: `input_file_id` (a `batch` file of `Ket.AI.Files`), `endpoint` (`/v1/chat/completions`,
      `/v1/responses`, `/v1/embeddings`, **[added]** `/v1/messages` for Anthropic Messages bodies and
      `/v1beta/generateContent` for Gemini `generateContent` bodies), `completion_window: "24h"`, `metadata` (≤ 16
      string pairs) and **[added]** `model` (else every line's `body.model`, which must agree: a batch lives at one
      provider). The model resolves like a request (alias or direct name, kind checked); the first target with a
      native batch API for the endpoint's format is used (`Ket.AI.Batches.Upstream`), else the first that serves the
      format natively runs it **emulated**: Ket sends the items one by one through the adapter (25 per job step, 5
      at a time), so every built-in apiType can batch. Line bodies are sent in the endpoint's own format (no
      translation between formats). The estimated cost (input bytes / 4 at the input price, `max_tokens` or 1024
      output tokens per item) is stored as `est_cost_micros`.
    * Progress: the Oban worker `Ket.AI.Jobs.Batch` (queue `ai_async`) calls `step/1` until a terminal state:
      native batches are polled (5 s, growing to 60 s), emulated ones run their next items. Past `expires_at` (the
      completion window) a batch is cancelled upstream and ends `expired` with what finished.
    * Completion: results become an output file (2xx answers, OpenAI's `{id, custom_id, response: {status_code,
      request_id, body}, error}` lines) and an error file (the rest), both `batch_output` files owned like the
      batch; then **one request row per item** (`Ket.AI.Internal.record/1`: the `ai_requests` row, spend, budget
      alerts and the `[:ket, :ai, :request]` event; its own `air_` id, `batch_id`, `custom_id`, `batch_mode` as
      properties, origin `app`) with the item's usage and batch price, and the batch's summed `usage` and
      `cost_micros`.
    * Cancel: `cancel/3` asks the provider (native) and marks `cancelling`; the next step ends it `cancelled`
      with the finished items.

  Public `vk` keys hold at most `vk_max_open_batches` (config, default 10) unfinished batches. A batch that has not
  ended 6 hours past `expires_at` (provider unreachable, output unwritable) ends `failed` (`not_ended`); one whose
  input cannot be read ends `failed` (`input_file_gone`). Native costs are half the list price (the providers'
  batch discount).

  shortcut: budgets are not reserved at submit yet: `est_cost_micros` is what `Ket.AI.Budgets` (#79) reserves and
  releases at the terminal state once it exists. Custom providers cannot batch (their scripts run per request).
  """
  import Ecto.Query

  alias Ket.AI.{
    Adapter,
    Attempt,
    Batch,
    Catalog,
    Files,
    Formats,
    Internal,
    Relay,
    Snapshot,
    StoredFile,
    Usage
  }

  alias Ket.AI.Batches.Upstream
  alias Ket.{Error, Repo, Storage}

  @endpoints %{
    "/v1/chat/completions" => :oa_chat,
    "/v1/responses" => :oa_resp,
    "/v1/embeddings" => :oa_embed,
    "/v1/messages" => :an_msg,
    "/v1beta/generateContent" => :gm_gen
  }
  @windows %{"24h" => 86_400}
  @chunk 25
  @concurrency 5
  @terminal [:completed, :failed, :expired, :cancelled]
  @default_output_tokens 1024
  # past expires_at + grace a batch that has not ended (upstream unreachable, output unwritable) fails
  @grace_s 6 * 3_600
  @default_vk_open 10

  @type ctx :: %{scope: map(), owner: Files.owner(), snap: map()}

  @doc "The accepted endpoints."
  def endpoints, do: Map.keys(@endpoints)

  @doc "Terminal statuses."
  def terminal, do: @terminal

  @doc """
  Creates a batch (see the moduledoc). `ctx`: `scope` (`org_id`, `project_id`, `env_id`), `owner`
  (`Ket.AI.Files.owner/0`), `snap` (the env's `Ket.AI.Snapshot`). `params` are string-keyed.
  """
  @spec create(ctx(), map()) :: {:ok, Batch.t()} | {:error, Error.t()}
  def create(ctx, params) do
    with :ok <- open_ok(ctx.owner, ctx.scope.env_id),
         {:ok, format} <- endpoint(params["endpoint"]),
         {:ok, window} <- window(params["completion_window"]),
         {:ok, meta} <- metadata(params["metadata"]),
         {:ok, file} <- input_file(ctx, params["input_file_id"]),
         {:ok, lines} <- lines(file, params["endpoint"]),
         {:ok, model} <- batch_model(params["model"], lines),
         key_kind = if(ctx.owner.kind == :vk, do: :vk, else: :sk),
         {:ok, [first | _] = ts} <- Snapshot.resolve(ctx.snap, model, key_kind),
         :ok <- kind_ok(first, Formats.kind(format)),
         {:ok, t, mode, entry} <- pick(ts, format, ctx.snap) do
      id = Ket.ID.generate("batch")
      up_lines = Enum.map(lines, &upstream_line(&1, format, t.upstream_model))

      with {:ok, upstream_id} <- submit(mode, t, format, up_lines, id) do
        now = DateTime.utc_now()

        row =
          Repo.insert!(%Batch{
            id: id,
            org_id: ctx.scope.org_id,
            project_id: ctx.scope.project_id,
            env_id: ctx.scope.env_id,
            key_id: ctx.owner[:key_id],
            owner: Atom.to_string(ctx.owner.kind),
            provider_id: t.provider.id,
            alias_id: t[:alias_id],
            model: t[:alias] || model,
            upstream_model: t.upstream_model,
            endpoint: params["endpoint"],
            mode: mode,
            status: :in_progress,
            upstream_id: upstream_id,
            input_file_id: file.id,
            completion_window: params["completion_window"],
            request_counts: %{"total" => length(lines), "completed" => 0, "failed" => 0},
            metadata: meta,
            times: %{"in_progress_at" => DateTime.to_unix(now)},
            est_cost_micros: discount(mode, estimate(lines, entry)),
            expires_at: DateTime.add(now, window, :second)
          })

        {:ok, _} = Oban.insert(Ket.AI.Jobs.Batch.new(%{"batch_id" => row.id}))
        {:ok, row}
      end
    end
  end

  # a public vk key holds at most `vk_max_open_batches` unfinished batches (config, default 10)
  defp open_ok(%{kind: :vk, key_id: k}, env_id) do
    max =
      Keyword.get(Application.get_env(:ket, Ket.AI, []), :vk_max_open_batches, @default_vk_open)

    n =
      Repo.aggregate(
        from(b in Batch,
          where: b.env_id == ^env_id and b.key_id == ^k and b.status not in ^@terminal
        ),
        :count
      )

    if n < max,
      do: :ok,
      else:
        {:error,
         Error.new(:rate_limited, "a vk key has at most #{max} unfinished batches", %{
           reason: "too_many_batches"
         })}
  end

  defp open_ok(_owner, _env_id), do: :ok

  defp endpoint(e) do
    case Map.fetch(@endpoints, e) do
      {:ok, f} -> {:ok, f}
      :error -> bad("endpoint is one of #{Enum.join(Enum.sort(Map.keys(@endpoints)), ", ")}")
    end
  end

  defp window(w) do
    case Map.fetch(@windows, w) do
      {:ok, s} -> {:ok, s}
      :error -> bad("completion_window is 24h")
    end
  end

  defp metadata(nil), do: {:ok, %{}}

  defp metadata(m) when is_map(m) and map_size(m) <= 16 do
    if Enum.all?(m, fn {k, v} ->
         is_binary(k) and byte_size(k) <= 64 and is_binary(v) and byte_size(v) <= 512
       end),
       do: {:ok, m},
       else: bad("metadata values are strings (keys ≤ 64, values ≤ 512 characters)")
  end

  defp metadata(_), do: bad("metadata is an object of at most 16 string pairs")

  defp input_file(ctx, id) when is_binary(id) do
    case Files.get(ctx.scope.env_id, id, ctx.owner) do
      {:ok, %{purpose: "batch"} = f} -> {:ok, f}
      {:ok, _} -> bad("input_file_id must be a file with purpose batch")
      e -> e
    end
  end

  defp input_file(_ctx, _), do: bad("input_file_id is required")

  defp lines(file, endpoint) do
    with {:ok, data} <- Files.read(file),
         {:ok, lines} <- Files.batch_lines(data) do
      case Enum.find_index(lines, &(&1["url"] != endpoint)) do
        nil -> {:ok, lines}
        i -> bad("line #{i + 1}: url must be the batch endpoint #{endpoint}")
      end
    end
  end

  defp batch_model(m, lines) when is_binary(m) and m != "" do
    case Enum.find(lines, &(&1["body"]["model"] not in [nil, :null, m])) do
      nil -> {:ok, m}
      l -> bad("request #{l["custom_id"]} names another model than the batch's #{m}")
    end
  end

  defp batch_model(_, lines) do
    case lines |> Enum.map(& &1["body"]["model"]) |> Enum.uniq() do
      [m] when is_binary(m) and m != "" ->
        {:ok, m}

      _ ->
        bad(
          "every request names the same model (a batch runs at one provider), or set model on the batch"
        )
    end
  end

  defp kind_ok(t, kind) do
    case Map.get(t, :kind, :chat) do
      k when k == kind or k == nil ->
        :ok

      k ->
        {:error,
         Error.new(
           :invalid_input,
           "#{t[:alias] || "#{t.provider.slug}/#{t.upstream_model}"} is a #{k} model; this endpoint serves #{kind}",
           %{reason: "wrong_kind"}
         )}
    end
  end

  # a native batch API first, else the first target that serves the format (run emulated)
  defp pick(ts, format, snap) do
    overrides = Map.get(snap, :overrides, %{})
    kind = Formats.kind(format)

    entry = fn t -> Catalog.entry(t.provider, t.upstream_model, overrides) end

    serves? = fn t ->
      t.provider.api_type != :custom and
        format in Adapter.formats(t.provider, kind, t.upstream_model, entry_data(entry.(t)))
    end

    cond do
      t = Enum.find(ts, &(Upstream.native?(&1.provider, format) and serves?.(&1))) ->
        {:ok, t, :native, entry.(t)}

      t = Enum.find(ts, serves?) ->
        {:ok, t, :emulated, entry.(t)}

      true ->
        t = hd(ts)

        {:error,
         Error.new(
           :unsupported_feature,
           "#{t[:alias] || "#{t.provider.slug}/#{t.upstream_model}"}: no target serves #{format} batches"
         )}
    end
  end

  defp entry_data(nil), do: nil
  defp entry_data(e), do: e.data

  # the upstream body: the target's model (Gemini has it in the path), never streamed
  defp upstream_line(l, format, model) do
    body = Map.drop(l["body"], ["stream", "stream_options"])

    body =
      if format == :gm_gen, do: Map.delete(body, "model"), else: Map.put(body, "model", model)

    %{l | "body" => body}
  end

  defp submit(:emulated, _t, _format, _lines, _id), do: {:ok, nil}

  defp submit(:native, t, format, lines, id),
    do: Upstream.submit(t.provider, format, t.upstream_model, lines, id)

  defp estimate(lines, entry) do
    data = entry_data(entry)

    lines
    |> Enum.map(fn l ->
      b = l["body"]
      out = Enum.find_value(~w(max_tokens max_completion_tokens max_output_tokens), &int(b[&1]))
      u = Usage.normalize(:oa_chat, %{})
      u = %{u | input: div(byte_size(IO.iodata_to_binary(:json.encode(b))) + 3, 4)}
      u = %{u | output: out || @default_output_tokens}
      if data, do: elem(Catalog.cost(data, u), 0), else: 0
    end)
    |> Enum.sum()
  end

  defp int(n) when is_integer(n) and n > 0, do: n
  defp int(_), do: nil

  # --- reads and cancel ---------------------------------------------------------------------------------------------

  @doc "The batch `id` of the environment when `owner` may see it (a `vk` key: only its own)."
  @spec get(String.t(), String.t(), Files.owner()) :: {:ok, Batch.t()} | {:error, Error.t()}
  def get(env_id, id, owner) do
    with {:ok, _} <- Ket.ID.decode(id, "batch"),
         %Batch{} = b <- Repo.get_by(Batch, id: id, env_id: env_id),
         true <- owner.kind != :vk or b.key_id == owner.key_id do
      {:ok, b}
    else
      _ -> {:error, Error.new(:not_found, "no such batch")}
    end
  end

  @doc "Newest first, OpenAI style (`after` a batch id, `limit` 1..100, default 20): `{batches, has_more}`."
  @spec list(String.t(), Files.owner(), keyword()) ::
          {:ok, {[Batch.t()], boolean()}} | {:error, Error.t()}
  def list(env_id, owner, opts \\ []) do
    limit = opts[:limit] |> Kernel.||(20) |> min(100) |> max(1)
    q = from(b in Batch, where: b.env_id == ^env_id, order_by: [desc: b.id], limit: ^(limit + 1))
    q = if owner.kind == :vk, do: where(q, [b], b.key_id == ^owner.key_id), else: q

    q =
      case opts[:after] do
        nil ->
          {:ok, q}

        id ->
          case Ket.ID.decode(id, "batch") do
            {:ok, _} -> {:ok, where(q, [b], b.id < ^id)}
            _ -> bad("after is a batch id")
          end
      end

    with {:ok, q} <- q do
      rows = Repo.all(q)
      {:ok, {Enum.take(rows, limit), length(rows) > limit}}
    end
  end

  @doc "The page of the environment's batches for the `ai_batches.list` Op (`Ket.Repo.Page`, newest first)."
  @spec page(String.t(), atom() | nil, keyword()) ::
          {:ok, Ket.Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, status, opts) do
    q = from(b in Batch, where: b.env_id == ^env_id)
    q = if status, do: where(q, [b], b.status == ^status), else: q
    Repo.Page.query(q, [desc: :id], opts[:limit], opts[:after])
  end

  @doc "Asks for a batch to stop (see the moduledoc); a terminal batch is returned unchanged."
  @spec cancel(String.t(), String.t(), Files.owner()) :: {:ok, Batch.t()} | {:error, Error.t()}
  def cancel(env_id, id, owner) do
    with {:ok, b} <- get(env_id, id, owner) do
      if b.status in [:validating, :in_progress, :finalizing],
        do: request_cancel(b),
        else: {:ok, b}
    end
  end

  defp request_cancel(b) do
    if b.mode == :native, do: _ = with_provider(b, &Upstream.cancel(&1, b.upstream_id))

    b =
      b
      |> Ecto.Changeset.change(
        status: :cancelling,
        times: Map.put(b.times, "cancelling_at", System.os_time(:second))
      )
      |> Repo.update!()

    {:ok, _} = Oban.insert(Ket.AI.Jobs.Batch.new(%{"batch_id" => b.id}))
    {:ok, b}
  end

  # --- progress ------------------------------------------------------------------------------------------------------

  @doc """
  Advances batch `id` once (the worker's body): `:done` when terminal (or gone), `{:again, seconds}` otherwise.
  Opts: `now` (unix seconds, tests).
  """
  @spec step(String.t(), keyword()) :: :done | {:again, pos_integer()}
  def step(id, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)

    case Repo.get(Batch, id) do
      %Batch{status: s} = b when s not in @terminal ->
        case provider(b) do
          {:ok, p} -> advance(b, p, now)
          :error -> finish(fail(b, "provider_gone", "the batch's provider is no longer usable"))
        end

      _ ->
        :done
    end
  end

  defp finish(_), do: :done

  defp provider(b) do
    snap = Snapshot.get(b.env_id)

    case Enum.find(Map.values(snap.providers), &(&1.id == b.provider_id)) do
      nil -> :error
      p -> {:ok, p}
    end
  end

  defp with_provider(b, fun) do
    case provider(b) do
      {:ok, p} -> fun.(p)
      :error -> :error
    end
  end

  defp advance(b, p, now) do
    expires = DateTime.to_unix(b.expires_at)

    cond do
      now >= expires + @grace_s ->
        _ = delete_parts(b)

        finish(
          fail(b, "not_ended", "the batch did not end within 6 hours past its completion window")
        )

      now >= expires and not Map.has_key?(b.times, "expiring") ->
        expire(b, p, now)

      true ->
        progress(b, p, now)
    end
  end

  # the completion window just passed: stop the work and keep what finished
  defp expire(%{mode: :native} = b, p, now) do
    _ = Upstream.cancel(p, b.upstream_id)
    save(b, status: :cancelling, times: Map.put(b.times, "expiring", now))
    {:again, 5}
  end

  defp expire(b, p, now) do
    b = save(b, times: Map.put(b.times, "expiring", now))
    finalize(b, p, read_parts(b), now)
  end

  defp progress(%{mode: :native} = b, p, now), do: poll(b, p, now)

  defp progress(b, p, now) do
    if b.status == :cancelling or Map.has_key?(b.times, "expiring"),
      do: finalize(b, p, read_parts(b), now),
      else: run_chunk(b, p, now)
  end

  defp poll(b, p, now) do
    case Upstream.poll(p, b.upstream_id) do
      {:ok, %{state: :running, counts: c}} ->
        save(b, request_counts: merge_counts(b, c), polls: b.polls + 1)
        {:again, min(5 + b.polls * 5, 60)}

      {:ok, %{state: :failed, doc: doc}} ->
        finish(fail(b, "upstream_failed", String.slice(failure_message(doc), 0, 500)))

      {:ok, %{state: :ended, doc: doc}} ->
        ended(b, p, doc, now)

      {:error, _} ->
        retry_later(b)
    end
  end

  defp failure_message(%{"errors" => %{"data" => [%{"message" => m} | _]}}) when is_binary(m),
    do: m

  defp failure_message(%{"error" => %{"message" => m}}) when is_binary(m), do: m
  defp failure_message(_doc), do: "the provider failed the batch"

  defp ended(b, p, doc, now) do
    case Upstream.results(p, b.upstream_id, doc) do
      {:ok, results} -> finalize(b, p, keyed(b, results), now)
      {:error, _} -> retry_later(b)
    end
  end

  # transient trouble: try again later (`advance` fails the batch past the completion window plus @grace_s)
  defp retry_later(b) do
    save(b, polls: b.polls + 1)
    {:again, 60}
  end

  defp merge_counts(b, c) do
    total = if c["total"] > 0, do: c["total"], else: b.request_counts["total"]
    %{c | "total" => total}
  end

  # Gemini answers may carry no keys: map them to the input lines by position
  defp keyed(b, results) do
    if Enum.any?(results, &match?({:index, _}, &1.custom_id)) do
      ids = custom_ids(b)
      Enum.map(results, &key_result(&1, ids))
    else
      results
    end
  end

  defp custom_ids(b) do
    case input_lines(b) do
      {:ok, lines} -> Enum.map(lines, & &1["custom_id"])
      :error -> []
    end
  end

  defp key_result(%{custom_id: {:index, i}} = r, ids),
    do: %{r | custom_id: Enum.at(ids, i) || "item-#{i}"}

  defp key_result(r, _ids), do: r

  # read past the file's own expiry: `Ket.AI.Files` keeps a running batch's input (no delete, no prune)
  defp input_lines(b) do
    with %StoredFile{} = f <- Repo.get(StoredFile, b.input_file_id),
         {:ok, data} <- Files.read(f),
         {:ok, lines} <- Files.batch_lines(data) do
      {:ok, lines}
    else
      _ -> :error
    end
  end

  # emulated: the next @chunk items, @concurrency at a time; results go to a part object per chunk
  # shortcut: the input file is re-read and re-parsed every step; cache the parsed lines if large files show up
  defp run_chunk(b, p, now) do
    case input_lines(b) do
      {:ok, lines} ->
        run_chunk(b, p, lines, now)

      :error ->
        _ = delete_parts(b)
        finish(fail(b, "input_file_gone", "the batch's input file could not be read"))
    end
  end

  defp run_chunk(b, p, lines, now) do
    format = Map.fetch!(@endpoints, b.endpoint)
    {:ok, adapter} = Adapter.module(p)
    chunk = lines |> Enum.drop(b.cursor) |> Enum.take(@chunk)

    results =
      chunk
      |> Task.async_stream(&safe_item(p, adapter, format, b.upstream_model, &1),
        max_concurrency: @concurrency,
        timeout: :infinity,
        ordered: true
      )
      |> Enum.map(fn {:ok, r} -> r end)

    part = results |> Enum.map_join("\n", &Jason.encode!(part_line(&1))) |> Kernel.<>("\n")
    {:ok, _} = Storage.put(part_key(b, div(b.cursor, @chunk)), part)

    cursor = b.cursor + length(chunk)
    ok = Enum.count(results, &(&1.status_code in 200..299))

    b =
      save(b,
        cursor: cursor,
        request_counts: %{
          "total" => length(lines),
          "completed" => b.request_counts["completed"] + ok,
          "failed" => b.request_counts["failed"] + length(results) - ok
        }
      )

    if cursor >= length(lines) or chunk == [],
      do: finalize(b, p, read_parts(b), now),
      else: {:again, 1}
  end

  # one bad line fails its item, never the step (a rerun would bill the chunk's other items again)
  defp safe_item(p, adapter, format, model, line) do
    run_item(p, adapter, format, model, line)
  rescue
    _ -> item_crash(line)
  catch
    _, _ -> item_crash(line)
  end

  defp item_crash(line),
    do: %{
      custom_id: line["custom_id"],
      status_code: 0,
      body: nil,
      error: err(:internal, "the request could not be sent")
    }

  defp run_item(p, adapter, format, model, line) do
    body = upstream_line(line, format, model)["body"]
    a = %Attempt{format: format, upstream_model: model, body: body, stream: false}
    raw = IO.iodata_to_binary(:json.encode(body))

    with {:ok, req} <- adapter.build(p, a, raw),
         {:ok, r} <- Relay.open(req, ttfb_ms: 300_000),
         {:ok, resp} <- Relay.read_body(r, 32 * 1_048_576, 300_000) do
      body =
        case Jason.decode(resp) do
          {:ok, doc} -> doc
          _ -> resp
        end

      %{
        custom_id: line["custom_id"],
        status_code: r.status,
        body: body,
        error:
          if(r.status in 200..299,
            do: nil,
            else: %{"code" => "upstream_error", "message" => "the provider answered #{r.status}"}
          )
      }
    else
      {:error, %Error{} = e} ->
        %{custom_id: line["custom_id"], status_code: 0, body: nil, error: err(e.code, e.message)}

      {:error, _} ->
        %{
          custom_id: line["custom_id"],
          status_code: 0,
          body: nil,
          error: err(:upstream_error, "could not reach the provider")
        }
    end
  end

  defp err(code, msg), do: %{"code" => to_string(code), "message" => msg}

  defp part_line(r),
    do: %{"c" => r.custom_id, "s" => r.status_code, "b" => r.body, "e" => r.error}

  defp read_parts(b) do
    for i <- 0..(div(b.cursor + @chunk - 1, @chunk) - 1)//1,
        {:ok, data} <- [Storage.get(part_key(b, i))],
        l <- String.split(data, "\n"),
        l != "",
        {:ok, %{"c" => c} = m} <- [Jason.decode(l)],
        do: %{custom_id: c, status_code: m["s"], body: m["b"], error: m["e"]}
  end

  defp scope(b), do: %{org_id: b.org_id, project_id: b.project_id, env_id: b.env_id}

  defp part_key(b, i),
    do: Storage.key(scope(b), "ai-batches", "#{b.id}/part-#{i}", "jsonl", b.inserted_at)

  # --- terminal ------------------------------------------------------------------------------------------------------

  # the row is reloaded: a cancel that landed during the last step decides the terminal status
  defp finalize(b, p, results, now) do
    case Repo.get(Batch, b.id) do
      %Batch{status: s} = b when s not in @terminal -> finalize_fresh(b, p, results, now)
      _ -> :done
    end
  end

  # files first, then the terminal row, then the request events: a crash before the save re-runs only file writes,
  # never re-emits events (usage accounting)
  defp finalize_fresh(b, p, results, now) do
    format = Map.fetch!(@endpoints, b.endpoint)
    snap = Snapshot.get(b.env_id)
    entry = Catalog.entry(p, b.upstream_model, Map.get(snap, :overrides, %{}))
    owner = %{kind: :system, key_id: b.key_id}

    items =
      for {r, n} <- Enum.with_index(results, 1) do
        rid = Ket.ID.generate("air")
        Map.merge(r, %{rid: rid, line_id: "batch_req_#{b.id}_#{n}"})
      end

    {ok, failed} = Enum.split_with(items, &(&1.status_code in 200..299 and &1.error == nil))

    with {:ok, out} <- write(b, owner, ok, "output", &output_line/1),
         {:ok, errs} <- write_or_undo(b, owner, failed, out) do
      priced = price(b, format, entry, items)
      {usage, cost} = totals(priced)

      status =
        cond do
          Map.has_key?(b.times, "expiring") -> :expired
          b.status == :cancelling -> :cancelled
          true -> :completed
        end

      stamp =
        %{completed: "completed_at", expired: "expired_at", cancelled: "cancelled_at"}[status]

      b =
        save(b,
          status: status,
          output_file_id: out,
          error_file_id: errs,
          request_counts: %{
            "total" => max(b.request_counts["total"] || 0, length(items)),
            "completed" => length(ok),
            "failed" => length(failed)
          },
          usage: usage,
          cost_micros: cost,
          times: b.times |> Map.put("finalizing_at", now) |> Map.put(stamp, now)
        )

      emit_items(b, p, format, priced)
      _ = delete_parts(b)
      :done
    else
      # the parts stay: the next step writes the files again
      :error -> retry_later(b)
    end
  end

  defp write_or_undo(b, owner, failed, out) do
    case write(b, owner, failed, "error", &output_line/1) do
      {:ok, errs} ->
        {:ok, errs}

      :error ->
        if out, do: _ = Files.delete(b.env_id, out, owner)
        :error
    end
  end

  defp delete_parts(%{mode: :emulated} = b) do
    for i <- 0..(div(b.cursor + @chunk - 1, @chunk) - 1)//1, do: Storage.delete(part_key(b, i))
  end

  defp delete_parts(_b), do: []

  defp output_line(i),
    do: %{
      "id" => i.line_id,
      "custom_id" => i.custom_id,
      "response" =>
        if(i.status_code > 0,
          do: %{"status_code" => i.status_code, "request_id" => i.rid, "body" => i.body}
        ),
      "error" => i.error
    }

  defp write(_b, _owner, [], _name, _fun), do: {:ok, nil}

  defp write(b, owner, items, name, fun) do
    data = Enum.map_join(items, "\n", &Jason.encode!(fun.(&1))) <> "\n"

    case Files.create(scope(b), owner, data, %{
           purpose: "batch_output",
           filename: "#{b.id}_#{name}.jsonl"
         }) do
      {:ok, f} -> {:ok, f.id}
      {:error, _} -> :error
    end
  end

  # each item with its usage, estimated flag and cost
  defp price(b, format, entry, items) do
    for i <- items do
      {usage, est} = item_usage(format, i)
      c = if usage && entry, do: elem(Catalog.cost(entry.data, usage), 0), else: 0
      {i, usage, est, discount(b.mode, c)}
    end
  end

  # native batch APIs (OpenAI, Anthropic, Gemini) bill half the list price
  defp discount(:native, micros), do: div(micros, 2)
  defp discount(_mode, micros), do: micros

  defp totals(priced) do
    Enum.reduce(priced, {%{"input" => 0, "output" => 0}, 0}, fn {_i, usage, _est, c},
                                                                {sum, cost} ->
      sum =
        if usage,
          do: %{"input" => sum["input"] + usage.input, "output" => sum["output"] + usage.output},
          else: sum

      {sum, cost + c}
    end)
  end

  # one request row per item (04 §25.6) through `Ket.AI.Internal.record/1`: the key's request (origin `app`), at the
  # batch price already computed (native batches bill half)
  defp emit_items(b, p, format, priced) do
    for {i, usage, est, c} <- priced do
      status = if(i.status_code in 200..299, do: :ok, else: :upstream_error)

      Internal.record(%{
        request_id: i.rid,
        duration_us: 0,
        org_id: b.org_id,
        env_id: b.env_id,
        key_id: b.key_id,
        key_kind: owner_kind(b.owner),
        origin: :app,
        purpose: nil,
        model: b.model,
        alias_id: b.alias_id,
        provider_id: p.id,
        provider_slug: p.slug,
        api_type: p.api_type,
        upstream_model: b.upstream_model,
        model_kind: Formats.kind(format),
        ingress_format: format,
        egress_format: format,
        attempts: 1,
        usage: usage,
        usage_estimated: est,
        charge: %{provider: c, cost: c, insured: false},
        finish_reason: nil,
        status: status,
        http_status: i.status_code,
        error: if(i.error, do: i.error["code"]),
        batch_id: b.id,
        batch_mode: b.mode,
        custom_id: i.custom_id,
        properties: %{batch_id: b.id, batch_mode: b.mode, custom_id: i.custom_id || ""},
        # shortcut: the item's request is not kept past submit (only its result), so only the response is stored
        response: i.body && Jason.encode!(i.body)
      })
    end

    :ok
  end

  defp item_usage(format, %{body: body}) when is_map(body) do
    {u, _finish} = Usage.extract(format, Jason.encode!(body))

    case Usage.normalize(format, u) do
      nil -> {nil, true}
      usage -> {usage, false}
    end
  end

  defp item_usage(_format, _item), do: {nil, false}

  defp owner_kind("sk"), do: :sk
  defp owner_kind("vk"), do: :vk
  defp owner_kind(_), do: :member

  defp fail(b, code, msg) do
    save(b,
      status: :failed,
      errors: [%{"code" => code, "message" => msg}],
      times: Map.put(b.times, "failed_at", System.os_time(:second))
    )
  end

  defp save(b, changes), do: b |> Ecto.Changeset.change(changes) |> Repo.update!()

  @doc "The OpenAI batch object of a row (plus Ket's `ket` details)."
  @spec view(Batch.t()) :: map()
  def view(b) do
    t = b.times

    %{
      "id" => b.id,
      "object" => "batch",
      "endpoint" => b.endpoint,
      "model" => b.model,
      "errors" => if(b.errors == [], do: nil, else: %{"object" => "list", "data" => b.errors}),
      "input_file_id" => b.input_file_id,
      "completion_window" => b.completion_window,
      "status" => Atom.to_string(b.status),
      "output_file_id" => b.output_file_id,
      "error_file_id" => b.error_file_id,
      "created_at" => DateTime.to_unix(b.inserted_at),
      "in_progress_at" => t["in_progress_at"],
      "expires_at" => DateTime.to_unix(b.expires_at),
      "finalizing_at" => t["finalizing_at"],
      "completed_at" => t["completed_at"],
      "failed_at" => t["failed_at"],
      "expired_at" => t["expired_at"],
      "cancelling_at" => t["cancelling_at"],
      "cancelled_at" => t["cancelled_at"],
      "request_counts" => b.request_counts,
      "metadata" => b.metadata,
      "usage" => %{
        "input_tokens" => b.usage["input"] || 0,
        "output_tokens" => b.usage["output"] || 0,
        "total_tokens" => (b.usage["input"] || 0) + (b.usage["output"] || 0)
      },
      "ket" => %{
        "provider_id" => b.provider_id,
        "upstream_model" => b.upstream_model,
        "mode" => Atom.to_string(b.mode),
        "est_cost_micros" => b.est_cost_micros,
        "cost_micros" => b.cost_micros
      }
    }
  end

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end

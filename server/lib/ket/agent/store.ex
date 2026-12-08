defmodule Ket.Agent.Store do
  @moduledoc """
  Persistence of agent runs (07 §5.1 durability, §5.17): `agent_runs` rows and their `agent_events`. A run writes at
  step boundaries only: one transaction per batch of events plus the run's counters (`last_seq` = the last event).
  Text is persisted as completed blocks (`text.done`), never per delta.

  `messages/1` rebuilds the OpenAI Chat history a rehydrated run sends (07 §5.1 "rehydrated from the DB"): user
  messages from `msg.user`, one assistant message per turn from its `text.done` and `tool.start` events, then that
  turn's `tool.result` contents. A call without a result (the node died mid-step) gets an `interrupted` result, so
  the history stays valid and no call is replayed.
  """
  import Ecto.Query

  alias Ket.Agent.{AgentEvent, AgentRun, Workspace}
  alias Ket.{Error, Repo}

  @doc "Inserts a new run."
  @spec insert_run(map()) :: {:ok, AgentRun.t()} | {:error, term()}
  def insert_run(attrs), do: AgentRun |> struct(attrs) |> Repo.insert()

  @doc "The run `id` or nil."
  @spec get(String.t()) :: AgentRun.t() | nil
  def get(id) do
    case Ket.ID.decode(id, "agr") do
      :error -> nil
      _ -> Repo.get(AgentRun, id)
    end
  end

  @doc """
  Appends `events` (`[{type, payload}]`, payload with string keys) after `run.last_seq` and applies `changes` to
  the run, in one transaction. Returns the updated run and the stored events as API maps.
  """
  @spec persist(AgentRun.t(), [{String.t(), map()}], map()) :: {AgentRun.t(), [map()]}
  def persist(run, events, changes) do
    now = DateTime.utc_now()

    rows =
      events
      |> Enum.with_index(run.last_seq + 1)
      |> Enum.map(fn {{type, payload}, seq} ->
        %{run_id: run.id, seq: seq, type: type, payload: payload, inserted_at: now}
      end)

    changes = Map.merge(changes, %{last_seq: run.last_seq + length(rows), updated_at: now})

    {:ok, run} =
      Repo.transact_write(fn ->
        if rows != [], do: Repo.insert_all(AgentEvent, rows)
        run |> Ecto.Changeset.change(changes) |> Repo.update()
      end)

    {run, Enum.map(rows, &view/1)}
  end

  @doc """
  Sets a run's `title` / `shared` (the member's own fields: the run process never writes them, so its next
  `persist/3`, which only writes what it changes, keeps them).
  """
  @spec update_meta(AgentRun.t(), map()) :: {:ok, AgentRun.t()} | {:error, Error.t()}
  def update_meta(run, attrs) when map_size(attrs) == 0, do: {:ok, run}

  def update_meta(run, attrs) do
    case run |> Ecto.Changeset.change(attrs) |> Repo.update() do
      {:ok, run} -> {:ok, run}
      {:error, _} -> {:error, Error.new(:internal, "could not update the run")}
    end
  end

  @doc "Events of `run_id` after `after_seq`, ascending, at most `limit`."
  @spec events(String.t(), non_neg_integer(), pos_integer()) :: [map()]
  def events(run_id, after_seq, limit) do
    from(e in AgentEvent,
      where: e.run_id == ^run_id and e.seq > ^after_seq,
      order_by: [asc: e.seq],
      limit: ^limit
    )
    |> Repo.all()
    |> Enum.map(&view/1)
  end

  @doc "An event as the API and the channel show it: `%{seq, at (epoch ms), type, payload}`."
  def view(e),
    do: %{
      seq: e.seq,
      at: DateTime.to_unix(e.inserted_at, :millisecond),
      type: e.type,
      payload: e.payload
    }

  @doc "Runs of `env_id` visible in a list: the member's own (all runs with `all: true`), newest first, paged."
  @spec list(String.t(), String.t() | nil, keyword()) ::
          {:ok, {[AgentRun.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, member_id, opts) do
    q = from(r in AgentRun, where: r.env_id == ^env_id)

    q =
      if opts[:all],
        do: q,
        else: from(r in q, where: r.member_id == ^member_id or r.shared == true)

    q = if opts[:status], do: from(r in q, where: r.status == ^opts[:status]), else: q
    q = if opts[:mine], do: from(r in q, where: r.member_id == ^member_id), else: q

    q
    |> Repo.Page.search([:title], opts[:q])
    |> Repo.Page.query([desc: :id], opts[:limit], opts[:after])
  end

  @doc "How many runs of `member_id` are working now (07 §5.15 concurrency)."
  @spec active(String.t()) :: non_neg_integer()
  def active(member_id),
    do:
      Repo.aggregate(
        from(r in AgentRun, where: r.member_id == ^member_id and r.status == :running),
        :count
      )

  @doc "The OpenAI Chat history of a run and its stored result handles, rebuilt from its events."
  @spec history(String.t()) :: {[map()], %{String.t() => String.t()}}
  def history(run_id) do
    events =
      from(e in AgentEvent, where: e.run_id == ^run_id, order_by: [asc: e.seq])
      |> Repo.all()

    {rebuild(events), stored(events)}
  end

  @doc "A run's stored result handles (`%{\"res_<n>\" => json text}`), 07 §5.11 `resultRef`s."
  @spec results(String.t()) :: %{String.t() => String.t()}
  def results(run_id) do
    from(e in AgentEvent,
      where: e.run_id == ^run_id and e.type == "tool.result",
      order_by: [asc: e.seq]
    )
    |> Repo.all()
    |> stored()
  end

  defp stored(events) do
    for %{type: "tool.result", payload: %{"result_ref" => ref, "stored" => s}} <- events,
        is_binary(ref) and is_binary(s),
        into: %{},
        do: {ref, s}
  end

  @doc "What the run's earlier tool calls proved (`Ket.Agent.Guards`), from their `tool.result` events."
  @spec evidence(String.t()) :: MapSet.t(String.t())
  def evidence(run_id) do
    # shortcut: reads every result payload (rehydration only); a typed column if runs grow to thousands of calls
    from(e in AgentEvent,
      where: e.run_id == ^run_id and e.type == "tool.result",
      select: e.payload
    )
    |> Repo.all()
    |> Enum.flat_map(&List.wrap(&1["evidence"]))
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  @doc false
  # public for the tests: events (structs or maps with type/payload) to messages
  def rebuild(events) do
    {acc, turn} =
      Enum.reduce(events, {[], nil}, fn e, {acc, turn} -> step(e.type, e.payload, acc, turn) end)

    turn |> flush(acc) |> Enum.reverse()
  end

  # reduce state: {messages reversed, current turn | nil}; a turn is %{n, text, calls, results}
  defp step("msg.user", %{"answer_to" => _}, acc, turn), do: {acc, turn}

  defp step("msg.user", p, acc, turn),
    do: {[user_message(p) | flush(turn, acc)], nil}

  defp step(type, %{"turn" => n} = p, acc, turn)
       when type in ["text.done", "tool.start", "tool.result"] do
    {acc, turn} =
      case turn do
        %{n: ^n} -> {acc, turn}
        _ -> {flush(turn, acc), %{n: n, text: [], calls: [], results: %{}}}
      end

    {acc, add(type, p, turn)}
  end

  defp step(_type, _p, acc, turn), do: {acc, turn}

  defp add("text.done", p, t), do: %{t | text: t.text ++ [p["text"] || ""]}
  defp add("tool.start", p, t), do: %{t | calls: t.calls ++ [p]}
  defp add("tool.result", p, t), do: %{t | results: Map.put(t.results, p["call_id"], p)}

  @doc """
  The user message of a `msg.user` payload; a page context (07 §5.6) and a dashboard workspace (08 §13,
  `Ket.Agent.Workspace`) are attached as text blocks.
  """
  def user_message(p) do
    text = p["text"] || ""

    content =
      case p["page_context"] do
        %{} = ctx when map_size(ctx) > 0 ->
          text <> "\n\n<page_context>" <> Jason.encode!(ctx) <> "</page_context>"

        _ ->
          text
      end

    content =
      case Workspace.text(p["workspace"]) do
        nil -> content
        block -> content <> "

" <> block
      end

    # 19 §12: a screenshot of the customer's site to match rides along as an image part
    case Workspace.image(get_in(p, ["workspace", "site_image"])) do
      nil ->
        %{"role" => "user", "content" => content}

      url ->
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => content},
            %{"type" => "image_url", "image_url" => %{"url" => url}}
          ]
        }
    end
  end

  # the finished turn's assistant message and its tool results, pushed onto the reversed list
  defp flush(nil, acc), do: acc

  defp flush(t, acc) do
    text = Enum.join(t.text, "\n\n")

    assistant =
      %{"role" => "assistant", "content" => if(text == "", do: nil, else: text)}
      |> then(fn m ->
        if t.calls == [],
          do: m,
          else: Map.put(m, "tool_calls", Enum.map(t.calls, &call/1))
      end)

    results =
      for c <- t.calls do
        r = t.results[c["call_id"]]

        %{
          "role" => "tool",
          "tool_call_id" => c["call_id"],
          "content" =>
            tool_content(
              (r && r["content"]) ||
                "interrupted: the run stopped before this call returned; it may or may not have applied",
              r && r["image"]
            )
        }
      end

    Enum.reverse(results) ++ [assistant | acc]
  end

  @doc """
  A tool message's content: the text, or the text and an image part when a dashboard-side tool (19 §12
  `ui_preview_snapshot`) returned a screenshot.
  """
  def tool_content(text, image) do
    case Workspace.image(image) do
      nil ->
        text

      url ->
        [
          %{"type" => "text", "text" => text},
          %{"type" => "image_url", "image_url" => %{"url" => url}}
        ]
    end
  end

  defp call(p),
    do: %{
      "id" => p["call_id"],
      "type" => "function",
      "function" => %{"name" => p["tool"], "arguments" => Jason.encode!(p["input"] || %{})}
    }
end

defmodule Ket.AI.Evals do
  @moduledoc """
  AI evals (04 §15.3, §25.8, #168): datasets (`Ket.AI.EvalDataset`, `dst_`, project) of items (`Ket.AI.EvalItem`,
  `dsi_`: input messages and/or prompt variables, expected output, metadata; added as JSON, imported from CSV or
  JSONL), evaluators (`Ket.AI.Evaluator`, `evl_`, project; kinds in `Ket.AI.Evals.Scorer`), runs
  (`Ket.AI.EvalRun`, `evr_`, env: 1–4 subjects — an alias or `<provider>/<model>`, or a managed prompt by label or
  version — over a dataset, run by `Ket.AI.Jobs.EvalRun` on queue `ai_async` with a cost cap, `Ket.AI.Evals.Runner`)
  and online evals (`Ket.AI.OnlineEval`, `evo_`, env: a sampled share of served proxy requests scored
  asynchronously by `Ket.AI.Jobs.OnlineEval`). Per-item results are ClickHouse `ai_eval_results` rows
  (`Ket.AI.Evals.Results`); a run's aggregate is its `summary`.

  Online evals are compiled into the env AI snapshot (`load_online/1`); the proxy samples with `sample/2` and hands
  the request's text and response to `enqueue_online/2` after the response is sent. Requests with log mode `none` or
  `metadata` (a hook's `setLogMode`) are never sampled.
  """
  import Ecto.Query

  alias Ket.AI.{EvalDataset, EvalItem, EvalRun, Evaluator, OnlineEval, Prompts, Snapshot, Text}
  alias Ket.AI.Evals.Scorer
  alias Ket.{Error, Repo, Tenancy}

  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @max_items_per_add 1_000
  @max_items_per_dataset 100_000
  @max_item_bytes 65_536
  @max_import_bytes 8 * 1024 * 1024
  @max_subjects 4
  @max_evaluators 10
  @max_run_items 10_000
  @max_cost_cap 1_000_000_000_000
  @max_params_bytes 16_384
  @max_online_per_env 20
  @online_text_max 32_768
  @online_backlog_max 5_000

  @doc "Most items one `add_items/4` or import takes."
  def max_items_per_add, do: @max_items_per_add

  @doc "Most items a dataset holds."
  def max_items_per_dataset, do: @max_items_per_dataset

  # --- datasets ---------------------------------------------------------------------------------------------------

  @doc "A page of the project's datasets by slug."
  @spec list_datasets(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def list_datasets(project_id, opts) do
    from(d in EvalDataset, where: d.project_id == ^project_id and is_nil(d.deleted_at))
    |> Repo.Page.query([asc: :slug], opts[:limit], opts[:after])
  end

  @doc "A dataset of the project by `dst_` id or slug."
  @spec fetch_dataset(String.t(), String.t()) :: {:ok, EvalDataset.t()} | {:error, Error.t()}
  def fetch_dataset(project_id, ref),
    do: fetch(EvalDataset, "dst", project_id, ref, "dataset")

  @doc "Creates a dataset (`slug`, `name` (default the slug), `description`)."
  @spec create_dataset(String.t(), map()) :: {:ok, EvalDataset.t()} | {:error, Error.t()}
  def create_dataset(project_id, attrs) do
    tx(fn ->
      with :ok <- slug_ok(attrs[:slug]),
           :ok <- free(EvalDataset, project_id, attrs.slug, "dataset"),
           {:ok, fields} <- dataset_fields(%{name: attrs.slug}, attrs) do
        {:ok,
         Repo.insert!(
           struct(EvalDataset, Map.merge(fields, %{project_id: project_id, slug: attrs.slug}))
         )}
      end
    end)
  end

  @doc "Updates a dataset's `name` / `description`. Returns `{new, old}`."
  @spec update_dataset(String.t(), String.t(), map()) ::
          {:ok, {EvalDataset.t(), EvalDataset.t()}} | {:error, Error.t()}
  def update_dataset(project_id, ref, attrs) do
    tx(fn ->
      with {:ok, d} <- fetch_dataset(project_id, ref),
           {:ok, fields} <- dataset_fields(Map.take(d, [:name, :description]), attrs) do
        {:ok, {d |> Ecto.Changeset.change(fields) |> Repo.update!(), d}}
      end
    end)
  end

  @doc "Deletes a dataset (soft: its slug is free again; runs keep pointing at it)."
  @spec delete_dataset(String.t(), String.t()) :: {:ok, EvalDataset.t()} | {:error, Error.t()}
  def delete_dataset(project_id, ref) do
    tx(fn ->
      with {:ok, d} <- fetch_dataset(project_id, ref),
           do: {:ok, d |> Ecto.Changeset.change(deleted_at: now()) |> Repo.update!()}
    end)
  end

  defp dataset_fields(base, attrs) do
    f = Map.merge(base, Map.take(attrs, [:name, :description]))

    cond do
      not (is_binary(f.name) and byte_size(f.name) in 1..200) ->
        invalid("name is 1 to 200 bytes")

      not (is_nil(f[:description]) or
               (is_binary(f.description) and byte_size(f.description) <= 2_000)) ->
        invalid("description is at most 2000 bytes")

      true ->
        {:ok, f}
    end
  end

  # --- items ------------------------------------------------------------------------------------------------------

  @doc "A page of a dataset's items in insertion order."
  @spec list_items(String.t(), String.t(), keyword()) ::
          {:ok, {EvalDataset.t(), Repo.Page.page()}} | {:error, Error.t()}
  def list_items(project_id, ref, opts) do
    with {:ok, d} <- fetch_dataset(project_id, ref),
         {:ok, page} <-
           from(i in EvalItem, where: i.dataset_id == ^d.id)
           |> Repo.Page.query([asc: :id], opts[:limit], opts[:after]),
         do: {:ok, {d, page}}
  end

  @doc """
  Adds items (`[%{"input" => text} | %{"messages" => [...], "variables" => %{}, "expected" => ..., "metadata" =>
  %{}}]`, at most #{@max_items_per_add}) to a dataset. Returns `{dataset, ids}`.
  """
  @spec add_items(String.t(), String.t(), [map()], String.t()) ::
          {:ok, {EvalDataset.t(), [String.t()]}} | {:error, Error.t()}
  def add_items(project_id, ref, items, source \\ "manual") do
    tx(fn ->
      with {:ok, d} <- fetch_dataset(project_id, ref),
           :ok <- count_ok(items, d),
           {:ok, rows} <- normalize_items(items, source),
           do: insert_items(d, rows)
    end)
  end

  defp insert_items(d, rows) do
    at = now()

    # ids sorted so the list order (by id) is the insertion order within one millisecond too
    ids = rows |> Enum.map(fn _ -> Ket.ID.generate("dsi") end) |> Enum.sort()

    rows =
      rows
      |> Enum.zip(ids)
      |> Enum.map(fn {r, id} -> Map.merge(r, %{id: id, dataset_id: d.id, inserted_at: at}) end)

    for chunk <- Enum.chunk_every(rows, 200), do: Repo.insert_all(EvalItem, chunk)
    n = length(rows)

    # conditional: concurrent adds that read the same item_count cannot pass the limit together
    from(x in EvalDataset,
      where: x.id == ^d.id and x.item_count + ^n <= ^@max_items_per_dataset
    )
    |> Repo.update_all(inc: [item_count: n], set: [updated_at: at])
    |> case do
      {1, _} ->
        {:ok, {%{d | item_count: d.item_count + n, updated_at: at}, Enum.map(rows, & &1.id)}}

      _ ->
        invalid("a dataset holds at most #{@max_items_per_dataset} items")
    end
  end

  @doc """
  Imports items from `data` in `format` `csv` (a header row; columns `input`, `messages` (JSON), `variables` (JSON),
  `expected`, `metadata` (JSON); any other column is a prompt variable) or `jsonl` (one item object per line).
  """
  @spec import_items(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, {EvalDataset.t(), [String.t()]}} | {:error, Error.t()}
  def import_items(_project_id, _ref, _format, data) when byte_size(data) > @max_import_bytes,
    do: invalid("data is at most #{@max_import_bytes} bytes")

  def import_items(project_id, ref, "jsonl", data) do
    data
    |> String.split(["\r\n", "\n"], trim: true)
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {line, n}, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, %{} = item} -> {:cont, {:ok, [item | acc]}}
        _ -> {:halt, invalid("line #{n} is not a JSON object")}
      end
    end)
    |> case do
      {:ok, items} -> add_items(project_id, ref, Enum.reverse(items), "jsonl")
      e -> e
    end
  end

  def import_items(project_id, ref, "csv", data) do
    case csv(data) do
      {:ok, [header | rows]} ->
        header = Enum.map(header, &String.trim/1)

        with {:ok, items} <- csv_items(header, rows),
             do: add_items(project_id, ref, items, "csv")

      {:ok, []} ->
        invalid("the CSV has no header row")

      e ->
        e
    end
  end

  def import_items(_project_id, _ref, _format, _data), do: invalid("format is csv or jsonl")

  defp csv_items(header, rows) do
    rows
    |> Enum.reject(&(&1 == [""]))
    |> Enum.with_index(2)
    |> Enum.reduce_while({:ok, []}, &csv_row(&1, &2, header))
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      e -> e
    end
  end

  defp csv_row({row, n}, _acc, header) when length(row) != length(header),
    do: {:halt, invalid("CSV row #{n} has #{length(row)} fields, the header #{length(header)}")}

  defp csv_row({row, n}, {:ok, acc}, header) do
    case csv_item(Enum.zip(header, row)) do
      {:ok, item} -> {:cont, {:ok, [item | acc]}}
      {:error, msg} -> {:halt, invalid("CSV row #{n}: #{msg}")}
    end
  end

  defp csv_item(pairs) do
    Enum.reduce_while(pairs, {:ok, %{}}, fn
      {_k, ""}, acc ->
        {:cont, acc}

      {k, v}, {:ok, item} when k in ["messages", "variables", "metadata"] ->
        case Jason.decode(v) do
          {:ok, j} -> {:cont, {:ok, Map.put(item, k, j)}}
          _ -> {:halt, {:error, "#{k} is not JSON"}}
        end

      {k, v}, {:ok, item} when k in ["input", "expected"] ->
        {:cont, {:ok, Map.put(item, k, unguard(v))}}

      {k, v}, {:ok, item} ->
        {:cont, {:ok, Map.update(item, "variables", %{k => v}, &Map.put_new(&1, k, v))}}
    end)
  end

  # the CSV export prefixes a cell that starts like a formula with ' (spreadsheet formula injection): undo it
  defp unguard("'" <> rest = v),
    do: if(String.starts_with?(rest, ["=", "+", "-", "@", "\t", "\r"]), do: rest, else: v)

  defp unguard(v), do: v

  # RFC 4180: quoted fields with "" escapes and line breaks inside quotes
  @doc false
  @spec csv(String.t()) :: {:ok, [[String.t()]]} | {:error, Error.t()}
  def csv(data), do: csv(data, [], [], "", false)

  defp csv(<<>>, row, rows, field, false), do: {:ok, Enum.reverse(finish_row(row, field, rows))}
  defp csv(<<>>, _row, _rows, _field, true), do: invalid("the CSV has an unterminated quote")

  defp csv(<<"\"\"", rest::binary>>, row, rows, f, true),
    do: csv(rest, row, rows, f <> "\"", true)

  defp csv(<<"\"", rest::binary>>, row, rows, f, true), do: csv(rest, row, rows, f, false)
  defp csv(<<"\"", rest::binary>>, row, rows, "", false), do: csv(rest, row, rows, "", true)

  defp csv(<<c::utf8, rest::binary>>, row, rows, f, true),
    do: csv(rest, row, rows, <<f::binary, c::utf8>>, true)

  defp csv(<<",", rest::binary>>, row, rows, f, false), do: csv(rest, [f | row], rows, "", false)

  defp csv(<<"\r\n", rest::binary>>, row, rows, f, false),
    do: csv(rest, [], finish_row(row, f, rows), "", false)

  defp csv(<<"\n", rest::binary>>, row, rows, f, false),
    do: csv(rest, [], finish_row(row, f, rows), "", false)

  defp csv(<<c::utf8, rest::binary>>, row, rows, f, false),
    do: csv(rest, row, rows, <<f::binary, c::utf8>>, false)

  defp csv(_bin, _row, _rows, _f, _q), do: invalid("the CSV is not UTF-8")

  defp finish_row([], "", rows), do: rows
  defp finish_row(row, f, rows), do: [Enum.reverse([f | row]) | rows]

  defp count_ok(items, d) when is_list(items) do
    cond do
      items == [] or length(items) > @max_items_per_add ->
        invalid("items lists 1 to #{@max_items_per_add} items")

      d.item_count + length(items) > @max_items_per_dataset ->
        invalid("a dataset holds at most #{@max_items_per_dataset} items")

      true ->
        :ok
    end
  end

  defp count_ok(_items, _d), do: invalid("items is a list")

  defp normalize_items(items, source) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, i}, {:ok, acc} ->
      case item(item) do
        {:ok, row} -> {:cont, {:ok, [Map.put(row, :source, source) | acc]}}
        {:error, msg} -> {:halt, invalid("items[#{i}] #{msg}")}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      e -> e
    end
  end

  @doc false
  # one item as row fields, or why it is not valid
  def item(%{} = item) do
    item = Map.new(item, fn {k, v} -> {to_string(k), v} end)
    messages = item_messages(item["input"], item["messages"])

    input =
      Map.reject(
        %{"messages" => messages, "variables" => item["variables"]},
        &(elem(&1, 1) == nil)
      )

    with :ok <- messages_ok(messages),
         :ok <- object_ok(item["variables"], "variables"),
         :ok <- if(input == %{}, do: {:error, "needs input, messages or variables"}, else: :ok),
         :ok <- object_ok(item["metadata"], "metadata"),
         {:ok, expected} <- expected(item["expected"]),
         :ok <- size_ok(input, item["metadata"], expected) do
      {:ok, %{input: input, expected: expected, metadata: item["metadata"] || %{}}}
    end
  end

  def item(_), do: {:error, "is an object"}

  defp item_messages(s, ms) when is_binary(s) and (is_list(ms) or is_nil(ms)),
    do: (ms || []) ++ [%{"role" => "user", "content" => s}]

  # a non-list messages is refused by messages_ok/1
  defp item_messages(_s, ms), do: ms

  defp object_ok(v, _name) when is_nil(v) or is_map(v), do: :ok
  defp object_ok(_v, name), do: {:error, "#{name} is an object"}

  defp messages_ok(nil), do: :ok

  defp messages_ok(ms) when is_list(ms) and length(ms) <= 100 do
    if Enum.all?(
         ms,
         &match?(
           %{"role" => r, "content" => c} when is_binary(r) and (is_binary(c) or is_list(c)),
           &1
         )
       ),
       do: :ok,
       else: {:error, "messages are [{role, content}]"}
  end

  defp messages_ok(_), do: {:error, "messages is a list of at most 100 messages"}

  defp expected(nil), do: {:ok, nil}
  defp expected(s) when is_binary(s), do: {:ok, s}
  defp expected(v), do: {:ok, Text.encode(v)}

  defp size_ok(input, metadata, expected) do
    n =
      byte_size(Jason.encode!(input)) + byte_size(Jason.encode!(metadata || %{})) +
        byte_size(expected || "")

    if n <= @max_item_bytes, do: :ok, else: {:error, "is over #{@max_item_bytes} bytes"}
  end

  @doc "Deletes items of a dataset by id. Returns `{dataset, deleted count}`."
  @spec delete_items(String.t(), String.t(), [String.t()]) ::
          {:ok, {EvalDataset.t(), non_neg_integer()}} | {:error, Error.t()}
  def delete_items(project_id, ref, ids) when is_list(ids) do
    tx(fn ->
      with {:ok, d} <- fetch_dataset(project_id, ref) do
        ids = Enum.filter(ids, &match?({:ok, _}, Ket.ID.decode(&1, "dsi")))

        {n, _} =
          Repo.delete_all(from(i in EvalItem, where: i.dataset_id == ^d.id and i.id in ^ids))

        from(x in EvalDataset, where: x.id == ^d.id)
        |> Repo.update_all(inc: [item_count: -n], set: [updated_at: now()])

        {:ok, {%{d | item_count: d.item_count - n}, n}}
      end
    end)
  end

  # --- evaluators -------------------------------------------------------------------------------------------------

  @doc "A page of the project's evaluators by slug."
  @spec list_evaluators(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def list_evaluators(project_id, opts) do
    from(e in Evaluator, where: e.project_id == ^project_id and is_nil(e.deleted_at))
    |> Repo.Page.query([asc: :slug], opts[:limit], opts[:after])
  end

  @doc "An evaluator of the project by `evl_` id or slug."
  @spec fetch_evaluator(String.t(), String.t()) :: {:ok, Evaluator.t()} | {:error, Error.t()}
  def fetch_evaluator(project_id, ref), do: fetch(Evaluator, "evl", project_id, ref, "evaluator")

  @doc "Creates an evaluator (`slug`, `name`, `kind`, `config`; the config is checked for the kind)."
  @spec create_evaluator(String.t(), map()) :: {:ok, Evaluator.t()} | {:error, Error.t()}
  def create_evaluator(project_id, attrs) do
    tx(fn ->
      with :ok <- slug_ok(attrs[:slug]),
           :ok <- free(Evaluator, project_id, attrs.slug, "evaluator"),
           {:ok, f} <- evaluator_fields(%{name: attrs.slug, config: %{}}, attrs) do
        {:ok,
         Repo.insert!(
           struct(Evaluator, Map.merge(f, %{project_id: project_id, slug: attrs.slug}))
         )}
      end
    end)
  end

  @doc "Updates an evaluator's `name`, `kind` or `config` (checked again). Returns `{new, old}`."
  @spec update_evaluator(String.t(), String.t(), map()) ::
          {:ok, {Evaluator.t(), Evaluator.t()}} | {:error, Error.t()}
  def update_evaluator(project_id, ref, attrs) do
    tx(fn ->
      with {:ok, e} <- fetch_evaluator(project_id, ref),
           {:ok, f} <- evaluator_fields(Map.take(e, [:name, :kind, :config]), attrs) do
        {:ok, {e |> Ecto.Changeset.change(f) |> Repo.update!(), e}}
      end
    end)
  end

  @doc "Deletes an evaluator (soft; online evals that use it skip it)."
  @spec delete_evaluator(String.t(), String.t()) :: {:ok, Evaluator.t()} | {:error, Error.t()}
  def delete_evaluator(project_id, ref) do
    tx(fn ->
      with {:ok, e} <- fetch_evaluator(project_id, ref),
           do: {:ok, e |> Ecto.Changeset.change(deleted_at: now()) |> Repo.update!()}
    end)
  end

  defp evaluator_fields(base, attrs) do
    f = Map.merge(base, Map.take(attrs, [:name, :kind, :config]))

    with :ok <-
           if(is_binary(f.name) and byte_size(f.name) in 1..200,
             do: :ok,
             else: invalid("name is 1 to 200 bytes")
           ),
         {:ok, config} <- Scorer.check(f[:kind], f.config || %{}) do
      {:ok, %{f | config: config}}
    else
      {:error, %Error{} = e} -> {:error, e}
      {:error, msg} -> invalid(msg)
    end
  end

  @doc "The evaluators of `refs` (ids or slugs) in order, every one of them existing."
  @spec evaluators(String.t(), [String.t()]) :: {:ok, [Evaluator.t()]} | {:error, Error.t()}
  def evaluators(project_id, refs) when is_list(refs) and refs != [] do
    if length(refs) > @max_evaluators do
      invalid("at most #{@max_evaluators} evaluators")
    else
      fetch_evaluators(project_id, Enum.uniq(refs))
    end
  end

  def evaluators(_project_id, _refs),
    do: invalid("evaluators lists 1 to #{@max_evaluators} evaluators")

  defp fetch_evaluators(project_id, refs) do
    Enum.reduce_while(refs, {:ok, []}, fn ref, {:ok, acc} ->
      case fetch_evaluator(project_id, to_string(ref)) do
        {:ok, e} -> {:cont, {:ok, [e | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, es} -> {:ok, Enum.reverse(es)}
      e -> e
    end
  end

  @doc "The live evaluators among `ids` (deleted ones are skipped)."
  @spec evaluators_by_id([String.t()]) :: [Evaluator.t()]
  def evaluators_by_id(ids) do
    rows = Repo.all(from(e in Evaluator, where: e.id in ^ids and is_nil(e.deleted_at)))
    by_id = Map.new(rows, &{&1.id, &1})
    for id <- ids, e = by_id[id], do: e
  end

  # --- runs -------------------------------------------------------------------------------------------------------

  @doc """
  Creates a run in `target`'s environment and enqueues it. `attrs`: `dataset` (id or slug), `subjects` (1–4 of
  `%{"model" => name}` or `%{"prompt" => slug, "label" | "version" => ..., "model" => override}`), `evaluators`
  (ids or slugs), `params` (OpenAI Chat names), `cost_cap_micros`, `max_items`, `name`.
  """
  @spec create_run(map(), map(), String.t()) :: {:ok, EvalRun.t()} | {:error, Error.t()}
  def create_run(target, attrs, created_by) do
    tx(fn ->
      with {:ok, d} <- fetch_dataset(target.project_id, to_string(attrs[:dataset] || "")),
           {:ok, subjects} <- subjects(target, attrs[:subjects]),
           {:ok, evs} <- evaluators(target.project_id, attrs[:evaluators]),
           {:ok, params} <- params(attrs[:params]),
           {:ok, cap} <- cap(attrs[:cost_cap_micros]),
           {:ok, max} <- max_items(attrs[:max_items]),
           :ok <- name_ok(attrs[:name]) do
        run =
          Repo.insert!(%EvalRun{
            project_id: target.project_id,
            env_id: target.env_id,
            dataset_id: d.id,
            name: attrs[:name],
            subjects: subjects,
            evaluator_ids: Enum.map(evs, & &1.id),
            params: params,
            cost_cap_micros: cap,
            max_items: max,
            status: :queued,
            items_total: min(d.item_count, max || @max_run_items) * length(subjects),
            created_by: created_by
          })

        {:ok, _} = Oban.insert(Ket.AI.Jobs.EvalRun.new(%{"run_id" => run.id}))
        {:ok, run}
      end
    end)
  end

  defp subjects(target, list)
       when is_list(list) and list != [] and length(list) <= @max_subjects do
    Enum.reduce_while(list, {:ok, []}, fn s, {:ok, acc} ->
      case subject(target, string_keys(s)) do
        {:ok, s} -> {:cont, {:ok, [s | acc]}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, ss} -> {:ok, Enum.reverse(ss)}
      e -> e
    end
  end

  defp subjects(_target, _list), do: invalid("subjects lists 1 to #{@max_subjects} subjects")

  defp string_keys(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp subject(_target, %{"model" => m, "prompt" => nil}), do: subject(nil, %{"model" => m})

  defp subject(_target, %{"model" => m} = s)
       when is_binary(m) and byte_size(m) in 1..512 and not is_map_key(s, "prompt"),
       do: {:ok, %{"model" => m}}

  defp subject(target, %{"prompt" => slug} = s) when is_binary(slug) do
    with {:ok, p} <- Prompts.fetch(target.project_id, slug),
         {:ok, v} <- prompt_version(target.env_id, p, s),
         :ok <-
           if(is_binary(s["model"] || v.model),
             do: :ok,
             else: invalid("prompt #{slug} names no model: give subject.model")
           ) do
      {:ok,
       Map.reject(
         %{
           "prompt" => p.slug,
           "version_id" => v.id,
           "version" => v.number,
           "label" => s["label"],
           "model" => s["model"]
         },
         &(elem(&1, 1) == nil)
       )}
    end
  end

  defp subject(_target, %{"preset" => _}),
    do: {:error, Error.new(:unsupported_feature, "preset subjects arrive with presets (#162)")}

  defp subject(_target, _s),
    do: invalid("a subject is {model} or {prompt, label | version, model?}")

  @doc false
  # the version a prompt subject names: a number or id, else the label (default production) in `env_id`
  def prompt_version(env_id, p, s) do
    case s["version"] || s["version_id"] do
      nil ->
        label = s["label"] || Prompts.default_label()

        case Enum.find(Prompts.details(p).labels, &(&1.env_id == env_id and &1.label == label)) do
          nil ->
            {:error,
             Error.new(:not_found, "prompt #{p.slug} has no label #{label} in this environment")}

          l ->
            Prompts.version(p, l.version_id)
        end

      v ->
        Prompts.version(p, v)
    end
  end

  defp params(nil), do: {:ok, %{}}

  defp params(%{} = p) do
    p = Map.new(p, fn {k, v} -> {to_string(k), v} end)

    cond do
      Map.has_key?(p, "stream") or Map.has_key?(p, "model") ->
        invalid("params cannot set model or stream")

      byte_size(Jason.encode!(p)) > @max_params_bytes ->
        invalid("params are at most #{@max_params_bytes} bytes")

      true ->
        {:ok, p}
    end
  end

  defp params(_), do: invalid("params is an object")

  defp cap(n) when is_integer(n) and n > 0 and n <= @max_cost_cap, do: {:ok, n}
  defp cap(_), do: invalid("cost_cap_micros is 1 to #{@max_cost_cap} (micro-USD)")

  defp max_items(nil), do: {:ok, nil}
  defp max_items(n) when is_integer(n) and n in 1..@max_run_items, do: {:ok, n}
  defp max_items(_), do: invalid("max_items is 1 to #{@max_run_items}")

  @doc "Most items a run scores."
  def max_run_items, do: @max_run_items

  defp name_ok(nil), do: :ok
  defp name_ok(n) when is_binary(n) and byte_size(n) <= 200, do: :ok
  defp name_ok(_), do: invalid("name is at most 200 bytes")

  @doc "A page of the environment's runs, newest first."
  @spec list_runs(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def list_runs(env_id, opts) do
    q = from(r in EvalRun, where: r.env_id == ^env_id)
    q = if opts[:status], do: where(q, [r], r.status == ^opts[:status]), else: q
    Repo.Page.query(q, [desc: :id], opts[:limit], opts[:after])
  end

  @doc "One run of the environment."
  @spec get_run(String.t(), String.t()) :: {:ok, EvalRun.t()} | {:error, Error.t()}
  def get_run(env_id, id) do
    with {:ok, _} <- decode(id, "evr", "run"),
         %EvalRun{} = r <- Repo.get_by(EvalRun, id: id, env_id: env_id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "no eval run #{inspect(id)} in this environment")}
    end
  end

  @doc "Cancels a queued or running run (the runner stops before its next batch). Returns `{new, old}`."
  @spec cancel_run(String.t(), String.t()) ::
          {:ok, {EvalRun.t(), EvalRun.t()}} | {:error, Error.t()}
  def cancel_run(env_id, id) do
    tx(fn ->
      with {:ok, r} <- get_run(env_id, id), do: cancel(r)
    end)
  end

  defp cancel(%EvalRun{status: status} = r) when status in [:queued, :running],
    do:
      {:ok,
       {r |> Ecto.Changeset.change(status: :canceled, finished_at: now()) |> Repo.update!(), r}}

  defp cancel(r), do: invalid("run #{r.id} is #{r.status}")

  # --- online evals -----------------------------------------------------------------------------------------------

  @doc "A page of the environment's online evals."
  @spec list_online(String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def list_online(env_id, opts) do
    from(o in OnlineEval, where: o.env_id == ^env_id)
    |> Repo.Page.query([asc: :id], opts[:limit], opts[:after])
  end

  @doc "One online eval of the environment."
  @spec get_online(String.t(), String.t()) :: {:ok, OnlineEval.t()} | {:error, Error.t()}
  def get_online(env_id, id) do
    with {:ok, _} <- decode(id, "evo", "online eval"),
         %OnlineEval{} = o <- Repo.get_by(OnlineEval, id: id, env_id: env_id) do
      {:ok, o}
    else
      _ -> {:error, Error.new(:not_found, "no online eval #{inspect(id)} in this environment")}
    end
  end

  @doc "Creates an online eval (`name`, `evaluators`, `sample_rate`, `models`, `enabled`) in `target`'s environment."
  @spec create_online(map(), map()) :: {:ok, OnlineEval.t()} | {:error, Error.t()}
  def create_online(target, attrs) do
    tx(fn ->
      n = Repo.aggregate(from(o in OnlineEval, where: o.env_id == ^target.env_id), :count)

      with :ok <- online_room(n),
           {:ok, f} <- online_fields(target, %{models: [], enabled: true}, attrs) do
        changed(target.env_id)
        {:ok, Repo.insert!(struct(OnlineEval, Map.put(f, :env_id, target.env_id)))}
      end
    end)
  end

  defp online_room(n) when n < @max_online_per_env, do: :ok

  defp online_room(_n),
    do: invalid("an environment has at most #{@max_online_per_env} online evals")

  @doc "Updates an online eval. Returns `{new, old}`."
  @spec update_online(map(), String.t(), map()) ::
          {:ok, {OnlineEval.t(), OnlineEval.t()}} | {:error, Error.t()}
  def update_online(target, id, attrs) do
    tx(fn ->
      with {:ok, o} <- get_online(target.env_id, id),
           base = Map.take(o, [:name, :evaluator_ids, :sample_rate, :models, :enabled]),
           {:ok, f} <- online_fields(target, base, attrs) do
        changed(target.env_id)
        {:ok, {o |> Ecto.Changeset.change(f) |> Repo.update!(), o}}
      end
    end)
  end

  @doc "Deletes an online eval (its result rows stay)."
  @spec delete_online(String.t(), String.t()) :: {:ok, OnlineEval.t()} | {:error, Error.t()}
  def delete_online(env_id, id) do
    tx(fn ->
      with {:ok, o} <- get_online(env_id, id) do
        Repo.delete!(o)
        changed(env_id)
        {:ok, o}
      end
    end)
  end

  defp online_fields(target, base, attrs) do
    f = Map.merge(base, Map.take(attrs, [:name, :sample_rate, :models, :enabled]))

    with {:ok, ids} <- online_evaluators(target, attrs[:evaluators], base[:evaluator_ids]),
         :ok <-
           if(is_binary(f[:name]) and byte_size(f.name) in 1..200,
             do: :ok,
             else: invalid("name is 1 to 200 bytes")
           ),
         :ok <-
           if(is_number(f[:sample_rate]) and f.sample_rate > 0 and f.sample_rate <= 1,
             do: :ok,
             else: invalid("sample_rate is above 0 and at most 1")
           ),
         :ok <- models_ok(f.models),
         :ok <- if(is_boolean(f.enabled), do: :ok, else: invalid("enabled is a boolean")) do
      {:ok, %{f | sample_rate: f.sample_rate / 1} |> Map.put(:evaluator_ids, ids)}
    end
  end

  defp online_evaluators(_target, nil, ids) when is_list(ids), do: {:ok, ids}

  defp online_evaluators(target, refs, _ids) do
    with {:ok, es} <- evaluators(target.project_id, refs), do: {:ok, Enum.map(es, & &1.id)}
  end

  defp models_ok(ms) when is_list(ms) and length(ms) <= 50 do
    if Enum.all?(ms, &(is_binary(&1) and byte_size(&1) in 1..512)),
      do: :ok,
      else: invalid("models are 1 to 512 byte names")
  end

  defp models_ok(_), do: invalid("models lists at most 50 model or alias names")

  @doc "The enabled online evals of `env_id` for the snapshot: `[%{id, rate, models}]` (`models` nil = every model)."
  @spec load_online(String.t()) :: [map()]
  def load_online(env_id) do
    from(o in OnlineEval, where: o.env_id == ^env_id and o.enabled, order_by: [asc: o.id])
    |> Repo.all()
    |> Enum.map(
      &%{
        id: &1.id,
        rate: &1.sample_rate,
        models: if(&1.models in [nil, []], do: nil, else: MapSet.new(&1.models))
      }
    )
  end

  @doc "The ids of `online` (snapshot entries) that sample this request, by its model names."
  @spec sample([map()], [String.t() | nil]) :: [String.t()]
  def sample([], _names), do: []

  def sample(online, names) do
    names = Enum.reject(names, &is_nil/1)

    for o <- online,
        o.models == nil or Enum.any?(names, &MapSet.member?(o.models, &1)),
        o.rate >= 1.0 or :rand.uniform() < o.rate,
        do: o.id
  end

  @doc """
  Enqueues one `Ket.AI.Jobs.OnlineEval` per sampled online eval. `data`: `env_id`, `request_id`, `model`, `input`
  (the request's text), `output` (the response text), both cut to #{@online_text_max} bytes. Never raises: a failed
  insert, or a queue `ai_online` backlog of #{@online_backlog_max} waiting jobs (scoring cannot keep up: the table
  must not grow without bound), drops the sample (`[:ket, :ai, :eval, :dropped]`).
  """
  @spec enqueue_online([String.t()], map()) :: :ok
  def enqueue_online([], _data), do: :ok

  def enqueue_online(ids, data) do
    if online_backlog?(),
      do: dropped(ids, "backlog"),
      else: insert_online(ids, data)
  end

  defp online_backlog? do
    from(j in Oban.Job,
      where: j.queue == "ai_online" and j.state in ["available", "scheduled"],
      select: j.id,
      offset: ^(@online_backlog_max - 1),
      limit: 1
    )
    |> Repo.one()
    |> is_integer()
  end

  defp dropped(ids, reason) do
    :telemetry.execute([:ket, :ai, :eval, :dropped], %{count: length(ids)}, %{reason: reason})
    :ok
  end

  defp insert_online(ids, data) do
    args = %{
      "env_id" => data.env_id,
      "request_id" => data.request_id,
      "model" => data.model,
      "input" => cut(data.input),
      "output" => cut(data.output)
    }

    jobs = Enum.map(ids, &Ket.AI.Jobs.OnlineEval.new(Map.put(args, "online_eval_id", &1)))
    Oban.insert_all(jobs)
    :ok
  rescue
    e -> dropped(ids, Exception.message(e))
  catch
    :exit, _ -> dropped(ids, "jobs unavailable")
  end

  defp cut(nil), do: ""

  defp cut(s) when byte_size(s) <= @online_text_max, do: s

  defp cut(s) do
    c = binary_part(s, 0, @online_text_max)
    if String.valid?(c), do: c, else: String.slice(c, 0, String.length(c) - 1)
  end

  # --- helpers ----------------------------------------------------------------------------------------------------

  @doc false
  def project_id(env_id), do: with(%{project_id: p} <- Tenancy.get_environment(env_id), do: p)

  defp fetch(schema, prefix, project_id, ref, what) when is_binary(ref) do
    q = from(r in schema, where: r.project_id == ^project_id and is_nil(r.deleted_at))

    q =
      case Ket.ID.decode(ref, prefix) do
        {:ok, _} -> where(q, [r], r.id == ^ref)
        :error -> where(q, [r], r.slug == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no #{what} #{inspect(ref)} in this project")}
      r -> {:ok, r}
    end
  end

  defp fetch(_schema, _prefix, _project_id, ref, what),
    do: {:error, Error.new(:not_found, "no #{what} #{inspect(ref)} in this project")}

  defp decode(id, prefix, what) when is_binary(id) do
    case Ket.ID.decode(id, prefix) do
      {:ok, b} -> {:ok, b}
      :error -> {:error, Error.new(:not_found, "no #{what} #{inspect(id)}")}
    end
  end

  defp decode(id, _prefix, what), do: {:error, Error.new(:not_found, "no #{what} #{inspect(id)}")}

  defp slug_ok(s) when is_binary(s) do
    if Regex.match?(@slug, s),
      do: :ok,
      else: invalid("slug is 1 to 64 of a-z, 0-9, _ and -, starting with a letter or digit")
  end

  defp slug_ok(_), do: invalid("slug is required")

  defp free(schema, project_id, slug, what) do
    if Repo.exists?(
         from(r in schema,
           where: r.project_id == ^project_id and r.slug == ^slug and is_nil(r.deleted_at)
         )
       ),
       do: {:error, Error.new(:conflict, "#{what} #{slug} already exists in this project")},
       else: :ok
  end

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))
  defp changed(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)
  defp now, do: DateTime.utc_now()
  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end

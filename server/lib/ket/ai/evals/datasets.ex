defmodule Ket.AI.Evals.Datasets do
  @moduledoc """
  Dataset tools beyond add and import (04 §15.3, as built Milestone F, owner item 3g):

    * **Hugging Face import**: `hf_preview/2` (Op `ai_eval_datasets.hf_preview`: the splits, columns, five sample
      rows, the row count and a suggested column mapping) and `hf_import/3` (Op `ai_eval_datasets.hf_import`: a
      `Ket.AI.Jobs.DatasetJob` that pages the viewer API's `/rows`, maps each row to an item, skips rows that make
      no valid item and appends the rest; the first `limit` rows from `offset`, or a seeded random sample). A token
      is the value of a project secret in this environment (`token_secret`), read by the job, never stored here.
      On success the dataset's `origin` records the source and whether it is public.
    * **Preprocess**: `preprocess/3` (Op `ai_eval_datasets.preprocess`) sends the items in batches of 1–200 to the
      hook `dataset.preprocess` of one deployed script, which returns the batch transformed (map, filter, split;
      `undefined` keeps it). A dry run sends the first `sample` items and returns them before and after, writing
      nothing; applying creates a new dataset (`origin` kind `preprocess`) filled by a job.
    * **Export**: `export/3` (Op `ai_eval_datasets.export`) writes the items as JSONL or CSV in the import format to
      `Ket.Storage` and returns a one-hour signed link; `huggingface` returns the source's parquet files instead,
      for a dataset imported from a public Hugging Face dataset.

  A dataset's `job` (`kind`, `status` queued | running | done | failed, `done`, `total`, `added`, `skipped`,
  `error`, times) is the progress of the job writing into it; one at a time. `fail_stale/1` (job
  `Ket.AI.Jobs.EvalSweep`) fails jobs whose dataset row has not moved for 15 minutes (a lost worker).
  """
  import Ecto.Query

  alias Ket.AI.{EvalDataset, EvalItem, Evals}
  alias Ket.AI.Evals.HF
  alias Ket.AI.Jobs.DatasetJob
  alias Ket.{Error, Repo, Secrets, Storage}
  alias Ket.Scripts.Dispatch

  @hook "dataset.preprocess"
  @max_import 10_000
  @max_batch 200
  @max_sample 200
  @preview_rows 5
  @preview_cell 2_000
  @link_s 3_600
  @stale_ms 15 * 60_000
  @input_cols ~w(input prompt question query instruction problem text sentence)
  @messages_cols ~w(messages conversations conversation chat dialog dialogue)
  @expected_cols ~w(expected answer output response completion target label solution chosen)
  @scalar ~w(string large_string int8 int16 int32 int64 uint8 uint16 uint32 uint64 float16 float32 float64 bool)

  @doc "The hook a preprocess runs."
  def hook, do: @hook

  @doc "Most rows one Hugging Face import takes."
  def max_import, do: @max_import

  # --- Hugging Face ------------------------------------------------------------------------------------------------

  @doc """
  Looks at a Hugging Face dataset for `target` (`project_id`, `env_id`): `attrs` `hf_dataset`, optional `config`,
  `split` (default: the first config's test, validation or train split) and `token_secret`.
  """
  @spec hf_preview(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def hf_preview(target, attrs) do
    with {:ok, id} <- hf_id(attrs[:hf_dataset]),
         {:ok, token} <- token(target, attrs[:token_secret]),
         {:ok, splits} <- HF.splits(id, token),
         {:ok, {config, split}} <- pick_split(splits, attrs[:config], attrs[:split]),
         {:ok, page} <- HF.rows(id, config, split, 0, @preview_rows, token) do
      {:ok,
       %{
         hf_dataset: id,
         splits: splits,
         config: config,
         split: split,
         features: page.features,
         rows: Enum.map(page.rows, &preview_row(&1.row)),
         num_rows: page.total,
         mapping: suggest(page.features),
         public: token == nil or HF.public?(id)
       }}
    end
  end

  defp preview_row(row), do: Map.new(row, fn {k, v} -> {k, preview_cell(v)} end)

  defp preview_cell(v) when is_binary(v) and byte_size(v) > @preview_cell,
    do: String.slice(v, 0, @preview_cell) <> "…"

  defp preview_cell(v), do: v

  defp pick_split([], _config, _split),
    do: {:error, Error.new(:not_found, "the dataset has no splits")}

  defp pick_split(splits, config, split) when is_binary(config) and is_binary(split) do
    if Enum.any?(splits, &(&1.config == config and &1.split == split)),
      do: {:ok, {config, split}},
      else: invalid("the dataset has no split #{split} in config #{config}")
  end

  defp pick_split(splits, config, nil) do
    config = config || hd(splits).config

    case Enum.filter(splits, &(&1.config == config)) do
      [] -> invalid("the dataset has no config #{config}")
      in_config -> {:ok, {config, preferred(in_config)}}
    end
  end

  defp pick_split(splits, nil, split), do: pick_split(splits, hd(splits).config, split)

  defp preferred(splits) do
    names = Enum.map(splits, & &1.split)
    Enum.find(~w(test validation train), hd(names), &(&1 in names))
  end

  @doc "A column mapping guessed from the column names (`input` or `messages`, `expected`, scalar rest as metadata)."
  @spec suggest([map()]) :: map()
  def suggest(features) do
    names = Enum.map(features, & &1.name)
    find = fn cands -> Enum.find(names, &(String.downcase(&1) in cands)) end
    messages = find.(@messages_cols)
    input = if messages, do: nil, else: find.(@input_cols)
    expected = find.(@expected_cols)
    used = [messages, input, expected]

    meta =
      for %{name: n, type: t} <- features, n not in used, t in @scalar, do: n

    %{input: input, messages: messages, expected: expected, variables: [], metadata: meta}
  end

  @doc """
  Starts a Hugging Face import into dataset `ref` (`target`: `org_id`, `project_id`, `env_id`). `attrs`:
  `hf_dataset`, `config`, `split`, `mapping` (`input` | `messages` | `variables` required, `expected`,
  `metadata`), `limit` (1..#{@max_import}, default 1000), `offset`, `sample` (`first` | `random`), `seed`,
  `token_secret`. Returns the dataset with its queued `job`.
  """
  @spec hf_import(map(), String.t(), map()) :: {:ok, EvalDataset.t()} | {:error, Error.t()}
  def hf_import(target, ref, attrs) do
    with {:ok, d} <- Evals.fetch_dataset(target.project_id, ref),
         :ok <- idle(d),
         {:ok, spec} <- import_spec(attrs),
         {:ok, _token} <- token(target, spec["token_secret"]),
         :ok <- room(d) do
      job = new_job("hf_import", spec["limit"], %{"source" => spec["hf_dataset"]})

      args =
        Map.merge(spec, %{
          "kind" => "hf_import",
          "env_id" => target.env_id,
          "project_id" => target.project_id,
          "dataset_id" => d.id
        })

      start(d, job, args)
    end
  end

  defp import_spec(a) do
    limit = a[:limit] || 1_000
    offset = a[:offset] || 0

    with :ok <-
           checks([
             {HF.valid_id?(a[:hf_dataset]), "hf_dataset is an id such as openai/gsm8k"},
             {HF.valid_name?(a[:config]) and HF.valid_name?(a[:split]),
              "config and split are required"},
             {limit in 1..@max_import, "limit is 1 to #{@max_import}"},
             {is_integer(offset) and offset >= 0, "offset is 0 or more"},
             {(a[:sample] || "first") in ~w(first random), "sample is first or random"}
           ]),
         {:ok, m} <- mapping(a[:mapping]),
         do: {:ok, spec(a, limit, m)}
  end

  # the message of the first failed {ok?, message} check
  defp checks(list) do
    case Enum.find(list, fn {ok, _} -> not ok end) do
      nil -> :ok
      {_, msg} -> invalid(msg)
    end
  end

  defp spec(a, limit, m) do
    %{
      "hf_dataset" => a.hf_dataset,
      "config" => a.config,
      "split" => a.split,
      "limit" => limit,
      "offset" => a[:offset] || 0,
      "sample" => a[:sample] || "first",
      "seed" => a[:seed] || :rand.uniform(1_000_000_000),
      "mapping" => m,
      "token_secret" => a[:token_secret]
    }
  end

  defp mapping(%{} = m) do
    m = Map.new(m, fn {k, v} -> {to_string(k), v} end)
    cols = ~w(input messages expected) |> Enum.map(&m[&1]) |> Enum.reject(&is_nil/1)
    vars = m["variables"] || []
    lists = [vars, m["metadata"] || []]
    lists_ok = Enum.all?(lists, &(is_list(&1) and length(&1) <= 50))

    with :ok <-
           checks([
             {lists_ok, "mapping.variables and mapping.metadata list at most 50 columns"},
             {Enum.all?(cols ++ List.flatten(lists), &column?/1),
              "mapping names columns (1 to 200 characters)"},
             {m["input"] != nil or m["messages"] != nil or vars != [],
              "mapping needs an input, messages or variables column"}
           ]) do
      {:ok,
       %{
         "input" => m["input"],
         "messages" => m["messages"],
         "expected" => m["expected"],
         "variables" => vars,
         "metadata" => m["metadata"] || []
       }}
    end
  end

  defp mapping(_), do: invalid("mapping is required")

  defp column?(c), do: is_binary(c) and byte_size(c) in 1..200

  @doc """
  One Hugging Face row as a dataset item per `mapping`, or `:skip` when it makes no valid item. Text columns that
  hold other JSON are stored as JSON text; `messages` accepts `{role, content}` and ShareGPT `{from, value}`.
  """
  @spec row_item(map(), integer(), map()) :: {:ok, map()} | :skip
  def row_item(row, idx, m) do
    item =
      %{
        "input" => text(row[m["input"]]),
        "messages" => messages(row[m["messages"]]),
        "expected" => text(row[m["expected"]]),
        "variables" => columns(row, m["variables"]),
        "metadata" => Map.put(columns(row, m["metadata"]) || %{}, "hf_row", idx)
      }
      |> Map.reject(fn {_, v} -> v in [nil, "", %{}] end)

    case Evals.item(item) do
      {:ok, _} -> {:ok, item}
      {:error, _} -> :skip
    end
  end

  defp text(nil), do: nil
  defp text(s) when is_binary(s), do: s
  defp text(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp text(v), do: Jason.encode!(v)

  defp columns(_row, []), do: nil
  defp columns(row, cols), do: for(c <- cols, row[c] != nil, into: %{}, do: {c, row[c]})

  @roles %{"human" => "user", "gpt" => "assistant", "bot" => "assistant", "model" => "assistant"}

  defp messages(list) when is_list(list) and list != [] do
    Enum.map(list, fn
      %{} = m ->
        role = m["role"] || m["from"] || "user"
        %{"role" => Map.get(@roles, role, role), "content" => content(m)}

      other ->
        %{"role" => "user", "content" => text(other)}
    end)
  end

  defp messages(_), do: nil

  defp content(m) do
    case m["content"] || m["value"] || m["text"] do
      c when is_binary(c) or is_list(c) -> c
      c -> text(c) || ""
    end
  end

  # --- preprocess ----------------------------------------------------------------------------------------------------

  @doc """
  Preprocesses dataset `ref` with the `dataset.preprocess` hook of the deployed script `script` (`target` with
  `env_id`). `attrs`: `batch_size` (1..#{@max_batch}, default 50), `args` (passed to the hook), and either
  `dry_run: true` with `sample` (1..#{@max_sample}, default 10) → `{:ok, %{before, after}}`, or `target_slug`
  (default `<slug>-v2`, the next free) and `target_name` → `{:ok, new dataset}` filled by a job.
  """
  @spec preprocess(map(), String.t(), map()) ::
          {:ok, map() | EvalDataset.t()} | {:error, Error.t()}
  def preprocess(target, ref, attrs) do
    batch = attrs[:batch_size] || 50

    with {:ok, d} <- Evals.fetch_dataset(target.project_id, ref),
         :ok <-
           if(batch in 1..@max_batch, do: :ok, else: invalid("batch_size is 1 to #{@max_batch}")),
         :ok <- handler(target.env_id, attrs[:script]) do
      if attrs[:dry_run],
        do: dry_run(target, d, attrs, batch),
        else: apply_preprocess(target, d, attrs, batch)
    end
  end

  defp handler(env_id, script) when is_binary(script) and script != "" do
    if Dispatch.resolve(env_id, @hook, script: script) == [],
      do:
        {:error,
         Error.new(
           :not_found,
           "no deployed script #{script} handles #{@hook} in this environment",
           %{
             reason: "no_preprocess_handler"
           }
         )},
      else: :ok
  end

  defp handler(_env_id, _script), do: invalid("script is required")

  defp dry_run(target, d, attrs, batch) do
    sample = attrs[:sample] || 10

    with :ok <-
           if(sample in 1..@max_sample, do: :ok, else: invalid("sample is 1 to #{@max_sample}")),
         {:ok, {_, {items, _}}} <- Evals.list_items(target.project_id, d.id, limit: sample),
         before = Enum.map(items, &entry/1),
         {:ok, out} <- dry_batches(target, d, attrs, Enum.chunk_every(before, batch)),
         do: {:ok, %{before: before, after: out}}
  end

  defp dry_batches(target, d, attrs, chunks) do
    chunks
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {chunk, i}, {:ok, acc} ->
      case run_hook(target.env_id, attrs[:script], d, chunk, i, true, attrs[:args]) do
        {:ok, out} -> {:cont, {:ok, acc ++ out}}
        e -> {:halt, e}
      end
    end)
  end

  defp apply_preprocess(target, d, attrs, batch) do
    tx(fn ->
      with :ok <- idle_source(d),
           {:ok, slug} <- target_slug(target.project_id, d, attrs[:target_slug]),
           {:ok, t} <-
             Evals.create_dataset(target.project_id, %{
               slug: slug,
               name: attrs[:target_name] || "#{d.name} (preprocessed)" |> String.slice(0, 200)
             }) do
        t =
          t
          |> Ecto.Changeset.change(
            origin: %{
              "kind" => "preprocess",
              "from" => d.id,
              "from_slug" => d.slug,
              "script" => attrs.script
            }
          )
          |> Repo.update!()

        args = %{
          "kind" => "preprocess",
          "env_id" => target.env_id,
          "project_id" => target.project_id,
          "dataset_id" => t.id,
          "source_id" => d.id,
          "script" => attrs.script,
          "batch_size" => batch,
          "args" => attrs[:args]
        }

        start(
          t,
          new_job("preprocess", d.item_count, %{"source" => d.slug, "script" => attrs.script}),
          args
        )
      end
    end)
  end

  # a source being filled by its own job would be read half-written
  defp idle_source(d), do: idle(d)

  defp target_slug(project_id, _d, slug) when is_binary(slug) do
    case Evals.fetch_dataset(project_id, slug) do
      {:ok, _} -> {:error, Error.new(:conflict, "dataset #{slug} already exists in this project")}
      _ -> {:ok, slug}
    end
  end

  defp target_slug(project_id, d, nil) do
    base = String.slice(d.slug, 0, 60)

    2..99
    |> Enum.map(&"#{base}-v#{&1}")
    |> Enum.find(&match?({:error, _}, Evals.fetch_dataset(project_id, &1)))
    |> case do
      nil -> invalid("pick a target_slug")
      s -> {:ok, s}
    end
  end

  # what the hook sees: the import format plus the source item's id
  defp entry(i), do: Map.put(portable(i), "id", i.id)

  @doc false
  # one batch through the hook: the returned entries (each a valid item), the batch itself for undefined
  def run_hook(env_id, script, d, entries, index, dry?, args) do
    ctx = fn ->
      %{
        "dataset" => %{"id" => d.id, "slug" => d.slug, "name" => d.name},
        "entries" => entries,
        "batch" => %{"index" => index, "size" => length(entries), "dryRun" => dry?},
        "args" => args || %{}
      }
    end

    Dispatch.run(env_id, @hook, ctx,
      trigger_id: "preprocess:#{d.id}:#{index}",
      script: script,
      inline: true
    )
    |> hook_result(entries, index)
  end

  defp hook_result(:none, _entries, _index),
    do: {:error, Error.new(:not_found, "no #{@hook} handler is deployed in this environment")}

  defp hook_result({:ok, %{results: [out | _]}}, _entries, index), do: checked(out, index)
  defp hook_result({:ok, %{failures: [f | _]}}, _entries, _index), do: failed(f.status)
  defp hook_result({:ok, %{results: []}}, entries, _index), do: {:ok, entries}
  defp hook_result({:error, %Error{} = e}, _entries, _index), do: {:error, e}
  defp hook_result(_, _entries, _index), do: failed("no result")

  defp failed(status),
    do:
      {:error,
       Error.new(:hook_failed, "the #{@hook} hook failed: #{status}", %{reason: "hook_failed"})}

  defp checked(out, index) when is_list(out) do
    out
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {e, n}, {:ok, acc} ->
      case Evals.item(e) do
        # a kept `id` pairs the dry run's before and after; adding items ignores it
        {:ok, _} -> {:cont, {:ok, [e | acc]}}
        {:error, msg} -> {:halt, invalid("batch #{index}: entry #{n} #{msg}")}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  defp checked(_out, index), do: invalid("batch #{index}: the hook returned no array of entries")

  # --- export -------------------------------------------------------------------------------------------------------

  @doc """
  A download of dataset `ref` (`target`: `org_id`, `project_id`) in `format` `jsonl` or `csv` (the import format,
  a #{div(@link_s, 60)}-minute signed link), or `huggingface` (the parquet files of the public Hugging Face
  dataset it was imported from).
  """
  @spec export(map(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def export(target, ref, format) do
    with {:ok, d} <- Evals.fetch_dataset(target.project_id, ref), do: export_as(target, d, format)
  end

  defp export_as(
         _target,
         %{origin: %{"kind" => "huggingface", "public" => true} = o} = d,
         "huggingface"
       ) do
    with {:ok, files} <- HF.parquet(o["dataset"], o["config"], o["split"], nil) do
      {:ok,
       %{
         format: "huggingface",
         url: o["url"] || "https://huggingface.co/datasets/#{o["dataset"]}",
         expires_at: nil,
         items: d.item_count,
         files: files
       }}
    end
  end

  defp export_as(_target, _d, "huggingface"),
    do:
      {:error,
       Error.new(
         :invalid_input,
         "only a dataset imported from a public Hugging Face dataset links to Hugging Face",
         %{reason: "not_public_hf"}
       )}

  defp export_as(target, d, format) when format in ~w(jsonl csv) do
    key =
      Storage.key(
        %{org_id: target.org_id, project_id: target.project_id, env_id: "project"},
        "eval-exports",
        d.id,
        format
      )

    lines = if format == "csv", do: Stream.concat([:header], items(d)), else: items(d)
    encode = if format == "csv", do: &csv_line/1, else: &jsonl_line/1

    with {:ok, _} <- Storage.put(key, Stream.map(lines, &line(&1, encode))),
         {:ok, url} <- Storage.presign_get(key, @link_s, filename: "#{d.slug}.#{format}") do
      {:ok,
       %{
         format: format,
         url: url,
         expires_at: DateTime.add(DateTime.utc_now(), @link_s, :second),
         items: d.item_count,
         files: nil
       }}
    else
      {:error, %Error{} = e} -> {:error, e}
      {:error, _} -> {:error, Error.new(:unavailable, "the export could not be written")}
    end
  end

  defp export_as(_target, _d, _format), do: invalid("format is jsonl, csv or huggingface")

  defp line(:header, _encode), do: "input,messages,variables,expected,metadata\n"
  defp line(item, encode), do: encode.(item)

  # every item in id order, a page of 200 at a time
  defp items(d) do
    Stream.resource(
      fn -> nil end,
      fn
        :done ->
          {:halt, :done}

        cursor ->
          q = from(i in EvalItem, where: i.dataset_id == ^d.id)

          case Repo.Page.query(q, [asc: :id], 200, cursor) do
            {:ok, {rows, nil}} -> {rows, :done}
            {:ok, {rows, next}} -> {rows, next}
            _ -> {:halt, :done}
          end
      end,
      fn _ -> :ok end
    )
  end

  @doc "An item as an object of the import format (one user message as `input`)."
  @spec portable(EvalItem.t() | map()) :: map()
  def portable(i) do
    input = i.input || %{}

    base =
      case input["messages"] do
        [%{"role" => "user", "content" => c}] when is_binary(c) -> %{"input" => c}
        nil -> %{}
        ms -> %{"messages" => ms}
      end

    base
    |> Map.merge(%{
      "variables" => input["variables"],
      "expected" => i.expected,
      "metadata" => if(i.metadata in [nil, %{}], do: nil, else: i.metadata)
    })
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp jsonl_line(i), do: [Jason.encode!(portable(i)), "\n"]

  defp csv_line(i) do
    p = portable(i)

    [
      p["input"],
      p["messages"] && Jason.encode!(p["messages"]),
      p["variables"] && Jason.encode!(p["variables"]),
      p["expected"],
      p["metadata"] && Jason.encode!(p["metadata"])
    ]
    |> Enum.map_join(",", &csv_field/1)
    |> Kernel.<>("\n")
  end

  defp csv_field(nil), do: ""

  # a leading = + - @ tab or CR makes spreadsheets run the cell as a formula: prefix it with '
  defp csv_field(s) do
    s = if String.starts_with?(s, ["=", "+", "-", "@", "\t", "\r"]), do: "'" <> s, else: s

    if String.contains?(s, [",", "\"", "\n", "\r"]),
      do: "\"" <> String.replace(s, "\"", "\"\"") <> "\"",
      else: s
  end

  # --- jobs --------------------------------------------------------------------------------------------------------

  defp new_job(kind, total, extra) do
    Map.merge(extra, %{
      "kind" => kind,
      "status" => "queued",
      "total" => total,
      "done" => 0,
      "added" => 0,
      "skipped" => 0,
      "error" => nil,
      "started_at" => now_iso(),
      "finished_at" => nil
    })
  end

  defp start(d, job, args) do
    tx(fn ->
      d = d |> Ecto.Changeset.change(job: job) |> Repo.update!()
      {:ok, _} = Oban.insert(DatasetJob.new(args))
      {:ok, d}
    end)
  end

  # shortcut: read-then-write, so two imports started in the same instant both run (each appends its rows); a
  # conditional update on the JSON column would need per-database SQL
  defp idle(%{job: %{"status" => s}}) when s in ~w(queued running),
    do:
      {:error,
       Error.new(:conflict, "a job is already writing into this dataset", %{
         reason: "dataset_busy"
       })}

  defp idle(_d), do: :ok

  defp room(d) do
    if d.item_count < Evals.max_items_per_dataset(),
      do: :ok,
      else: invalid("the dataset is full (#{Evals.max_items_per_dataset()} items)")
  end

  @doc "Runs a `Ket.AI.Jobs.DatasetJob` (its args); a crash fails the dataset's job."
  @spec run(map()) :: :ok
  def run(%{"dataset_id" => id} = a) do
    case Repo.get(EvalDataset, id) do
      %{deleted_at: nil, job: %{"status" => "queued"} = job} = d ->
        job = put_job(d.id, Map.put(job, "status", "running"))

        try do
          finish(d.id, execute(a, d, job))
        rescue
          e -> finish(d.id, {:error, Exception.message(e), job})
        end

      _ ->
        :ok
    end
  end

  defp execute(%{"kind" => "hf_import"} = a, d, job) do
    target = %{project_id: a["project_id"], env_id: a["env_id"]}

    with {:ok, token} <- token(target, a["token_secret"]),
         {:ok, job} <- import_rows(a, d, job, token) do
      public = a["token_secret"] == nil or HF.public?(a["hf_dataset"])

      origin = %{
        "kind" => "huggingface",
        "dataset" => a["hf_dataset"],
        "config" => a["config"],
        "split" => a["split"],
        "public" => public,
        "url" => "https://huggingface.co/datasets/#{a["hf_dataset"]}"
      }

      Repo.update_all(from(x in EvalDataset, where: x.id == ^d.id), set: [origin: origin])
      {:ok, job}
    else
      {:error, %Error{message: m}} -> {:error, m, job}
      {:error, m, job} -> {:error, m, job}
    end
  end

  defp execute(%{"kind" => "preprocess"} = a, d, job) do
    case Repo.get(EvalDataset, a["source_id"]) do
      %{deleted_at: nil} = src -> preprocess_pages(a, d, src, job, nil, 0)
      _ -> {:error, "the source dataset was deleted", job}
    end
  end

  # --- import loop ---

  defp import_rows(%{"sample" => "random"} = a, d, job, token) do
    case HF.rows(a["hf_dataset"], a["config"], a["split"], 0, 1, token) do
      {:ok, %{total: total}} when is_integer(total) ->
        a["offset"]
        |> sample_indexes(total, a["limit"], a["seed"])
        |> Enum.group_by(&div(&1, HF.page_size()))
        |> Enum.sort()
        |> Enum.reduce_while({:ok, job}, fn {page, want}, {:ok, job} ->
          fetch_page(a, d, job, token, page * HF.page_size(), MapSet.new(want))
        end)

      {:ok, _} ->
        {:error, "Hugging Face did not say how many rows the split has", job}

      {:error, %Error{message: m}} ->
        {:error, m, job}
    end
  end

  defp import_rows(a, d, job, token), do: first_rows(a, d, job, token, a["offset"])

  defp first_rows(a, _d, %{"done" => done} = job, _token, _offset)
       when done >= :erlang.map_get("limit", a),
       do: {:ok, job}

  defp first_rows(a, d, job, token, offset) do
    n = min(a["limit"] - job["done"], HF.page_size())

    case HF.rows(a["hf_dataset"], a["config"], a["split"], offset, n, token) do
      {:ok, %{rows: []}} ->
        {:ok, job}

      {:ok, %{rows: rows}} ->
        with {:ok, job} <- add_rows(a, d, job, rows),
             do: first_rows(a, d, job, token, offset + length(rows))

      {:error, %Error{message: m}} ->
        {:error, m, job}
    end
  end

  defp fetch_page(a, d, job, token, offset, want) do
    case HF.rows(a["hf_dataset"], a["config"], a["split"], offset, HF.page_size(), token) do
      {:ok, %{rows: rows}} ->
        case add_rows(a, d, job, Enum.filter(rows, &MapSet.member?(want, &1.idx))) do
          {:ok, job} -> {:cont, {:ok, job}}
          e -> {:halt, e}
        end

      {:error, %Error{message: m}} ->
        {:halt, {:error, m, job}}
    end
  end

  @doc false
  # `n` distinct row indexes in offset..total-1, sorted, the same for the same seed
  def sample_indexes(offset, total, n, seed) do
    span = max(total - offset, 0)
    n = min(n, span)
    :rand.seed(:exsss, {seed, seed + 1, seed + 2})

    cond do
      n <= 0 -> []
      n * 2 > span -> offset..(total - 1)//1 |> Enum.shuffle() |> Enum.take(n) |> Enum.sort()
      true -> sparse_sample(offset, span, n)
    end
  end

  # n ≤ span / 2: draws until n distinct, without materializing a huge range
  defp sparse_sample(offset, span, n) do
    Stream.repeatedly(fn -> offset + :rand.uniform(span) - 1 end)
    |> Enum.reduce_while(MapSet.new(), fn i, acc ->
      acc = MapSet.put(acc, i)
      if MapSet.size(acc) >= n, do: {:halt, acc}, else: {:cont, acc}
    end)
    |> Enum.sort()
  end

  defp add_rows(a, d, job, rows) do
    {items, skipped} =
      Enum.reduce(rows, {[], 0}, fn r, {acc, s} ->
        case row_item(r.row, r.idx, a["mapping"]) do
          {:ok, item} -> {[item | acc], s}
          :skip -> {acc, s + 1}
        end
      end)

    added =
      case Enum.reverse(items) do
        [] ->
          {:ok, 0}

        list ->
          with {:ok, {_, ids}} <- Evals.add_items(d.project_id, d.id, list, "huggingface"),
               do: {:ok, length(ids)}
      end

    case added do
      {:ok, n} ->
        {:ok,
         put_job(d.id, %{
           job
           | "done" => job["done"] + length(rows),
             "added" => job["added"] + n,
             "skipped" => job["skipped"] + skipped
         })}

      {:error, %Error{message: m}} ->
        {:error, m, job}
    end
  end

  # --- preprocess loop ---

  defp preprocess_pages(a, d, src, job, cursor, index) do
    with {:ok, {_, {items, next}}} <-
           Evals.list_items(src.project_id, src.id, limit: a["batch_size"], after: cursor),
         {:ok, job} <- preprocess_batch(a, d, src, job, items, index) do
      if next, do: preprocess_pages(a, d, src, job, next, index + 1), else: {:ok, job}
    else
      {:error, %Error{message: m}} -> {:error, m, job}
      {:error, m, job} -> {:error, m, job}
    end
  end

  defp preprocess_batch(_a, _d, _src, job, [], _index), do: {:ok, job}

  defp preprocess_batch(a, d, src, job, items, index) do
    with {:ok, out} <-
           run_hook(
             a["env_id"],
             a["script"],
             src,
             Enum.map(items, &entry/1),
             index,
             false,
             a["args"]
           ),
         {:ok, n} <- add_all(d, out) do
      {:ok,
       put_job(d.id, %{
         job
         | "done" => job["done"] + length(items),
           "added" => job["added"] + n,
           "skipped" => job["skipped"] + max(length(items) - length(out), 0)
       })}
    end
  end

  defp add_all(d, out) do
    out
    |> Enum.chunk_every(Evals.max_items_per_add())
    |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, n} ->
      case Evals.add_items(d.project_id, d.id, chunk, "preprocess") do
        {:ok, {_, ids}} -> {:cont, {:ok, n + length(ids)}}
        e -> {:halt, e}
      end
    end)
  end

  # --- job state ---

  defp put_job(id, job) do
    Repo.update_all(from(x in EvalDataset, where: x.id == ^id),
      set: [job: job, updated_at: DateTime.utc_now()]
    )

    job
  end

  defp finish(id, {:ok, job}) do
    put_job(id, Map.merge(job, %{"status" => "done", "finished_at" => now_iso()}))
    :ok
  end

  defp finish(id, {:error, msg, job}) do
    put_job(
      id,
      Map.merge(job, %{"status" => "failed", "error" => msg, "finished_at" => now_iso()})
    )

    :ok
  end

  @doc "Fails the jobs whose dataset row has not moved for 15 minutes (their worker was lost). Returns how many."
  @spec fail_stale(DateTime.t()) :: non_neg_integer()
  def fail_stale(at \\ DateTime.utc_now()) do
    cutoff = DateTime.add(at, -@stale_ms, :millisecond)

    from(d in EvalDataset,
      where: not is_nil(d.job) and d.updated_at < ^cutoff and is_nil(d.deleted_at)
    )
    |> Repo.all()
    |> Enum.filter(&(&1.job["status"] in ~w(queued running)))
    |> Enum.map(fn d ->
      finish(d.id, {:error, "the job stopped (its worker was lost); start it again", d.job})
    end)
    |> length()
  end

  # --- helpers ---

  defp hf_id(id) do
    if HF.valid_id?(id), do: {:ok, id}, else: invalid("hf_dataset is an id such as openai/gsm8k")
  end

  defp token(_target, nil), do: {:ok, nil}

  defp token(target, name) when is_binary(name) do
    case Secrets.value(target.project_id, target.env_id, name) do
      {:ok, v} ->
        {:ok, String.trim(v)}

      {:error, _} ->
        {:error, Error.new(:not_found, "no secret #{name} with a value in this environment")}
    end
  end

  defp token(_target, _), do: invalid("token_secret is a secret name")

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))
  defp now_iso, do: DateTime.utc_now() |> DateTime.to_iso8601()
  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end

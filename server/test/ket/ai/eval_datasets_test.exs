defmodule Ket.AI.EvalDatasetsTest do
  # Eval dataset tools (04 §15.3, owner item 3g): the Hugging Face preview and import against a fake dataset viewer
  # (first rows and a seeded random sample, the column mapping, skipped rows, the token from a project secret, the
  # origin), the dataset.preprocess hook as a deployed Elixir hook (dry run, apply into a new dataset, no handler),
  # the JSONL / CSV export round trip, the scratchpad's dataset loader and stale jobs. Oban, the hook registry and
  # app env are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Secrets, Tenancy}
  alias Ket.AI.{EvalDataset, Evals}
  alias Ket.AI.Evals.Datasets
  alias Ket.AI.Jobs.DatasetJob
  alias Ket.Scripts.Bridge.Registry, as: BridgeRegistry
  alias Ket.Scripts.{Dispatch, ElixirHooks, Scratch}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @rows 250

  defmodule FakeHF do
    @moduledoc false
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)

      send(
        Application.get_env(:ket, :eval_datasets_test_pid),
        {:hf, conn.request_path, auth(conn)}
      )

      {status, body} = answer(conn.request_path, conn.query_params)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    defp auth(conn), do: conn |> get_req_header("authorization") |> List.first()

    defp answer("/splits", %{"dataset" => "acme/qa"}),
      do:
        {200,
         %{
           "splits" => [
             %{"dataset" => "acme/qa", "config" => "default", "split" => "train"},
             %{"dataset" => "acme/qa", "config" => "default", "split" => "test"}
           ]
         }}

    defp answer("/rows", %{"dataset" => "acme/qa", "offset" => o, "length" => l}) do
      {o, l} = {String.to_integer(o), String.to_integer(l)}

      rows =
        for i <- o..(min(o + l, 250) - 1)//1 do
          # every 10th row has no question: it makes no item
          q = if rem(i, 10) == 9, do: nil, else: "question #{i}"

          %{
            "row_idx" => i,
            "row" => %{"question" => q, "answer" => "answer #{i}", "level" => rem(i, 3)},
            "truncated_cells" => []
          }
        end

      {200,
       %{
         "features" => [
           %{
             "feature_idx" => 0,
             "name" => "question",
             "type" => %{"dtype" => "string", "_type" => "Value"}
           },
           %{
             "feature_idx" => 1,
             "name" => "answer",
             "type" => %{"dtype" => "string", "_type" => "Value"}
           },
           %{
             "feature_idx" => 2,
             "name" => "level",
             "type" => %{"dtype" => "int64", "_type" => "Value"}
           }
         ],
         "rows" => rows,
         "num_rows_total" => 250,
         "num_rows_per_page" => 100,
         "partial" => false
       }}
    end

    defp answer("/parquet", _q),
      do:
        {200,
         %{
           "parquet_files" => [
             %{
               "config" => "default",
               "split" => "test",
               "url" =>
                 "https://huggingface.co/datasets/acme/qa/resolve/refs%2Fconvert%2Fparquet/default/test/0000.parquet",
               "size" => 1234
             }
           ]
         }}

    defp answer("/api/datasets/acme/qa", _q),
      do: {200, %{"id" => "acme/qa", "private" => false, "gated" => false}}

    defp answer(_path, _q), do: {404, %{"error" => "The dataset does not exist"}}
  end

  @hook """
  defmodule Hooks do
    use Ket.Hooks

    @impl true
    def hooks, do: [{"dataset.preprocess", []}]

    @impl true
    def capabilities, do: []

    # drop entries without expected, upcase the answer, split "a|b" inputs in two
    @impl true
    def handle("dataset.preprocess", ctx, _api) do
      out =
        ctx["entries"]
        |> Enum.filter(& &1["expected"])
        |> Enum.flat_map(fn e ->
          e = %{e | "expected" => String.upcase(e["expected"])}

          case String.split(e["input"] || "", "|") do
            [a, b] -> [%{e | "input" => a}, %{e | "input" => b}]
            _ -> [e]
          end
        end)

      {:ok, out, []}
    end
  end
  """

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    bandit = start_supervised!({Bandit, plug: FakeHF, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    up = "http://127.0.0.1:#{port}"
    prev = Application.get_env(:ket, Ket.AI.Evals.HF)
    prev_storage = Application.get_env(:ket, Ket.Storage)
    root = Path.join(System.tmp_dir!(), "ket-dst-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: root)
    Application.put_env(:ket, :eval_datasets_test_pid, self())

    Application.put_env(:ket, Ket.AI.Evals.HF,
      viewer_url: up,
      hub_url: up,
      allow_hosts: ["127.0.0.1"],
      retry_ms: 0
    )

    on_exit(fn ->
      File.rm_rf(root)

      for {k, v} <- [{Ket.AI.Evals.HF, prev}, {Ket.Storage, prev_storage}] do
        if v, do: Application.put_env(:ket, k, v), else: Application.delete_env(:ket, k)
      end
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "dev", name: "D", kind: :development})

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    {:ok, _} = Evals.create_dataset(p.id, %{slug: "qa"})

    %{
      org: org,
      p: p,
      env: env,
      actor: actor,
      target: %{org_id: org.id, project_id: p.id, env_id: env.id}
    }
  end

  defp run(c, op, params), do: Ops.run(op, c.actor, params)

  # runs the queued dataset jobs, as Oban would
  defp perform_jobs do
    for j <-
          Repo.all(
            from(j in Oban.Job, where: j.worker == "Ket.AI.Jobs.DatasetJob", order_by: j.id)
          ) do
      DatasetJob.perform(j)
      Repo.delete!(j)
    end
  end

  defp items(c, ref) do
    {:ok, {_, {rows, _}}} = Evals.list_items(c.p.id, ref, limit: 200)
    rows
  end

  describe "Hugging Face" do
    test "preview: splits, the preferred split, columns, sample rows and a suggested mapping",
         c do
      assert {:ok, out} =
               run(c, "ai_eval_datasets.hf_preview", %{
                 "env_id" => c.env.id,
                 "hf_dataset" => "acme/qa"
               })

      assert out.config == "default" and out.split == "test" and out.num_rows == @rows
      assert length(out.splits) == 2 and length(out.rows) == 5
      assert Enum.map(out.features, & &1.name) == ~w(question answer level)

      assert out.mapping == %{
               input: "question",
               messages: nil,
               expected: "answer",
               variables: [],
               metadata: ["level"]
             }

      assert out.public

      assert {:error, %{code: :not_found}} =
               run(c, "ai_eval_datasets.hf_preview", %{
                 "env_id" => c.env.id,
                 "hf_dataset" => "acme/nope"
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_eval_datasets.hf_preview", %{
                 "env_id" => c.env.id,
                 "hf_dataset" => "acme/qa",
                 "config" => "default",
                 "split" => "dev"
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_eval_datasets.hf_preview", %{
                 "env_id" => c.env.id,
                 "hf_dataset" => "../etc"
               })
    end

    test "import: the first rows in order, skipped rows, the token secret and the origin", c do
      {:ok, _} =
        Secrets.create(
          %{org_id: c.org.id, project_id: c.p.id},
          %{name: "HF_TOKEN", values: %{c.env.id => "hf_abc"}},
          "t"
        )

      params = %{
        "env_id" => c.env.id,
        "dataset" => "qa",
        "hf_dataset" => "acme/qa",
        "config" => "default",
        "split" => "test",
        "mapping" => %{"input" => "question", "expected" => "answer", "metadata" => ["level"]},
        "limit" => 120,
        "offset" => 5,
        "token_secret" => "HF_TOKEN"
      }

      assert {:ok, d} = run(c, "ai_eval_datasets.hf_import", params)
      assert %{"kind" => "hf_import", "status" => "queued", "total" => 120} = d.job

      # one job per dataset at a time
      assert {:error, %{code: :conflict}} = run(c, "ai_eval_datasets.hf_import", params)

      perform_jobs()
      assert_received {:hf, "/rows", "Bearer hf_abc"}

      d = Repo.get!(EvalDataset, d.id)
      # rows 5..124: 12 of them (9, 19, ... 119) have no question
      assert %{"status" => "done", "done" => 120, "added" => 108, "skipped" => 12} = d.job
      assert d.item_count == 108

      assert %{
               "kind" => "huggingface",
               "dataset" => "acme/qa",
               "split" => "test",
               "public" => true
             } = d.origin

      [first | _] = items(c, "qa")
      assert first.input == %{"messages" => [%{"role" => "user", "content" => "question 5"}]}
      assert first.expected == "answer 5" and first.source == "huggingface"
      assert first.metadata == %{"level" => 2, "hf_row" => 5}

      assert {:error, %{code: :not_found}} =
               run(c, "ai_eval_datasets.hf_import", %{params | "token_secret" => "NOPE"})

      # a token secret leaves the install: a developer (ai:write, no secrets:read) may not pick one
      dev = Repo.insert!(%Member{email: "d#{System.unique_integer([:positive])}@b.c"})
      Repo.insert!(%Membership{org_id: c.org.id, member_id: dev.id, role: "member"})
      Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: dev.id, role: "developer"})
      dev = %{c.actor | id: dev.id}

      assert {:error, %{code: :forbidden}} =
               Ops.run("ai_eval_datasets.hf_preview", dev, %{
                 "env_id" => c.env.id,
                 "hf_dataset" => "acme/qa",
                 "token_secret" => "HF_TOKEN"
               })

      assert {:error, %{code: :invalid_input}} =
               run(c, "ai_eval_datasets.hf_import", %{
                 params
                 | "mapping" => %{"expected" => "answer"}
               })
    end

    test "import: a seeded random sample is distinct, sorted and repeatable", c do
      a = Datasets.sample_indexes(0, @rows, 40, 7)
      assert a == Datasets.sample_indexes(0, @rows, 40, 7)
      assert length(Enum.uniq(a)) == 40 and a == Enum.sort(a) and Enum.all?(a, &(&1 in 0..249))
      assert Datasets.sample_indexes(240, @rows, 50, 1) == Enum.to_list(240..249)
      assert Datasets.sample_indexes(300, @rows, 5, 1) == []

      assert {:ok, _} =
               run(c, "ai_eval_datasets.hf_import", %{
                 "env_id" => c.env.id,
                 "dataset" => "qa",
                 "hf_dataset" => "acme/qa",
                 "config" => "default",
                 "split" => "test",
                 "mapping" => %{"input" => "question"},
                 "limit" => 30,
                 "sample" => "random",
                 "seed" => 7
               })

      perform_jobs()
      {:ok, d} = Evals.fetch_dataset(c.p.id, "qa")
      want = Datasets.sample_indexes(0, @rows, 30, 7)
      assert d.job["done"] == 30
      assert d.item_count == Enum.count(want, &(rem(&1, 10) != 9))

      assert Enum.map(items(c, "qa"), & &1.metadata["hf_row"]) ==
               Enum.reject(want, &(rem(&1, 10) == 9))
    end

    test "row mapping: ShareGPT messages, variables, JSON text", _c do
      m = %{
        "input" => nil,
        "messages" => "conv",
        "expected" => "out",
        "variables" => ["lang"],
        "metadata" => []
      }

      row = %{
        "conv" => [
          %{"from" => "system", "value" => "Be brief"},
          %{"from" => "human", "value" => "Hi"}
        ],
        "out" => %{"a" => 1},
        "lang" => "en"
      }

      assert {:ok, item} = Datasets.row_item(row, 3, m)

      assert item["messages"] == [
               %{"role" => "system", "content" => "Be brief"},
               %{"role" => "user", "content" => "Hi"}
             ]

      assert item["expected"] == ~s({"a":1}) and item["variables"] == %{"lang" => "en"}
      assert :skip = Datasets.row_item(%{"conv" => nil}, 0, m)
    end
  end

  describe "preprocess" do
    setup c do
      if :ets.whereis(:ket_bridge_calls) == :undefined, do: start_supervised!(BridgeRegistry)
      start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 4})

      {:ok, _} =
        Evals.add_items(c.p.id, "qa", [
          %{"input" => "one", "expected" => "a"},
          %{"input" => "two|three", "expected" => "b"},
          %{"input" => "four"},
          %{
            "messages" => [
              %{"role" => "system", "content" => "s"},
              %{"role" => "user", "content" => "five"}
            ],
            "expected" => "c"
          }
        ])

      :ok
    end

    defp deploy(c) do
      {:ok, v} =
        ElixirHooks.create(c.target, %{slug: "cleaner", files: %{"hooks.ex" => @hook}}, "mem_t")

      {:ok, _} = ElixirHooks.load(c.p.id, v.id)
      {:ok, hooks} = ElixirHooks.handlers(v.id, %{deployment_id: "dpl_pre"}, script: "cleaner")

      :ok =
        Dispatch.install(c.env.id, %{
          version: 1,
          project_id: c.p.id,
          org_id: c.org.id,
          hooks: hooks
        })
    end

    test "without a handler: not found, nothing created", c do
      assert {:error, %{code: :not_found, details: %{reason: "no_preprocess_handler"}}} =
               run(c, "ai_eval_datasets.preprocess", %{
                 "env_id" => c.env.id,
                 "dataset" => "qa",
                 "script" => "cleaner"
               })

      assert {:error, %{code: :not_found}} = Evals.fetch_dataset(c.p.id, "qa-v2")
    end

    test "dry run on a sample, then apply into a new dataset in batches", c do
      deploy(c)

      assert {:ok, %{dataset: nil, before: before, after: out}} =
               run(c, "ai_eval_datasets.preprocess", %{
                 "env_id" => c.env.id,
                 "dataset" => "qa",
                 "script" => "cleaner",
                 "dry_run" => true,
                 "sample" => 3,
                 "batch_size" => 2
               })

      assert Enum.map(before, & &1["input"]) == ["one", "two|three", "four"]
      assert Enum.all?(before, &String.starts_with?(&1["id"], "dsi_"))

      assert Enum.map(out, &{&1["input"], &1["expected"]}) == [
               {"one", "A"},
               {"two", "B"},
               {"three", "B"}
             ]

      assert {:error, %{code: :not_found}} = Evals.fetch_dataset(c.p.id, "qa-v2")

      assert {:ok, %{dataset: t}} =
               run(c, "ai_eval_datasets.preprocess", %{
                 "env_id" => c.env.id,
                 "dataset" => "qa",
                 "script" => "cleaner",
                 "batch_size" => 3
               })

      assert t.slug == "qa-v2" and t.name == "qa (preprocessed)"
      assert %{"kind" => "preprocess", "from_slug" => "qa", "script" => "cleaner"} = t.origin
      perform_jobs()

      t = Repo.get!(EvalDataset, t.id)
      assert %{"status" => "done", "done" => 4, "added" => 4, "skipped" => 0} = t.job
      rows = items(c, "qa-v2")
      assert Enum.map(rows, & &1.expected) == ~w(A B B C)
      assert Enum.all?(rows, &(&1.source == "preprocess"))
      assert List.last(rows).input["messages"] |> length() == 2

      # the next free slug
      assert {:ok, %{dataset: %{slug: "qa-v3"}}} =
               run(c, "ai_eval_datasets.preprocess", %{
                 "env_id" => c.env.id,
                 "dataset" => "qa",
                 "script" => "cleaner"
               })

      assert {:error, %{code: :conflict}} =
               run(c, "ai_eval_datasets.preprocess", %{
                 "env_id" => c.env.id,
                 "dataset" => "qa",
                 "script" => "cleaner",
                 "target_slug" => "qa-v2"
               })
    end
  end

  describe "export" do
    test "JSONL and CSV in the import format round-trip; huggingface only for a public source",
         c do
      items = [
        %{"input" => "hi, \"you\"", "expected" => "hello"},
        %{
          "messages" => [
            %{"role" => "system", "content" => "s"},
            %{"role" => "user", "content" => "u"}
          ]
        },
        %{"variables" => %{"ticket" => "x"}, "metadata" => %{"k" => 1}},
        %{"input" => "=HYPERLINK(\"http://x/\",\"y\")", "expected" => "-1"}
      ]

      {:ok, _} = Evals.add_items(c.p.id, "qa", items)

      for format <- ~w(jsonl csv) do
        assert {:ok, %{url: url, items: 4, expires_at: %DateTime{}}} =
                 run(c, "ai_eval_datasets.export", %{
                   "project_id" => c.p.id,
                   "dataset" => "qa",
                   "format" => format
                 })

        assert url =~ "/api/v1/objects/"
        [token] = Regex.run(~r{/objects/(.+)$}, url, capture: :all_but_first)
        {:ok, %{key: key}} = Ket.Storage.verify(token)
        {:ok, data} = Ket.Storage.get(key)

        slug = "copy-#{format}"
        {:ok, _} = Evals.create_dataset(c.p.id, %{slug: slug})
        assert {:ok, {_, ids}} = Evals.import_items(c.p.id, slug, format, data)
        assert length(ids) == 4

        assert Enum.map(items(c, slug), &Map.take(&1, [:input, :expected, :metadata])) ==
                 Enum.map(items(c, "qa"), &Map.take(&1, [:input, :expected, :metadata]))
      end

      assert {:error, %{code: :invalid_input, details: %{reason: "not_public_hf"}}} =
               run(c, "ai_eval_datasets.export", %{
                 "project_id" => c.p.id,
                 "dataset" => "qa",
                 "format" => "huggingface"
               })

      {:ok, d} = Evals.fetch_dataset(c.p.id, "qa")

      d
      |> Ecto.Changeset.change(
        origin: %{
          "kind" => "huggingface",
          "dataset" => "acme/qa",
          "config" => "default",
          "split" => "test",
          "public" => true
        }
      )
      |> Repo.update!()

      assert {:ok, %{format: "huggingface", files: [%{url: u, size: 1234}], url: page}} =
               run(c, "ai_eval_datasets.export", %{
                 "project_id" => c.p.id,
                 "dataset" => "qa",
                 "format" => "huggingface"
               })

      assert u =~ "0000.parquet" and page == "https://huggingface.co/datasets/acme/qa"
    end
  end

  test "the scratchpad loads a dataset with its entries in the import format", c do
    {:ok, _} = Evals.add_items(c.p.id, "qa", [%{"input" => "hi", "expected" => "hello"}])
    call = %{scratch: %{actor: c.actor}, org_id: c.org.id, project_id: c.p.id, env_id: c.env.id}

    assert {:ok, %{dataset: %{slug: "qa"}, entries: [e], truncated: false}} =
             Scratch.load(call, %{"kind" => "dataset", "id" => "qa"})

    assert %{"input" => "hi", "expected" => "hello", "id" => "dsi_" <> _} = e
  end

  test "a job whose dataset row stopped moving fails; a running job takes no second one", c do
    {:ok, d} = Evals.fetch_dataset(c.p.id, "qa")
    old = DateTime.add(DateTime.utc_now(), -20 * 60, :second)

    Repo.update_all(from(x in EvalDataset, where: x.id == ^d.id),
      set: [job: %{"kind" => "hf_import", "status" => "running", "done" => 3}, updated_at: old]
    )

    assert {:error, %{code: :conflict, details: %{reason: "dataset_busy"}}} =
             Datasets.hf_import(c.target, "qa", %{})

    assert Datasets.fail_stale() == 1

    assert %{"status" => "failed", "error" => "the job stopped" <> _} =
             Repo.get!(EvalDataset, d.id).job

    assert Datasets.fail_stale() == 0
  end
end

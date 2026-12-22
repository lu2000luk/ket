defmodule Ket.Legal.RenderE2ETest do
  # The legal-pdf pipeline for real (22 §14.5): priv/runtime/render/legal.js on a sandbox workerd process lays every
  # built-in template out, twice to the same bytes. Needs workerd (the dev image has it; excluded otherwise).
  use ExUnit.Case, async: false

  @moduletag :workerd

  alias Ket.Legal.{Builtin, Render, Settings}
  alias Ket.Scripts.Runtime

  @facts [__DIR__, "fixtures/facts.json"] |> Path.join() |> File.read!() |> Jason.decode!()

  setup do
    dir = Path.join(System.tmp_dir!(), "ket-legal-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    me = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :scripts, :proc, :ready],
      fn _, _, _, _ -> send(me, :proc_ready) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(id)
      File.rm_rf(dir)
    end)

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

  defp meta, do: %{title: "Test", lang: "en", paper: "a4", footer: "DPA-2026-0001 · v1"}

  test "every built-in template lays out, and the same text gives the same bytes" do
    company = Map.new(Settings.keys(), &{&1, "Acme #{&1}"})

    party = %{
      legal_name: "Łódź Μονάδα Компания s.r.o.",
      address: "Main Street 1",
      country: nil,
      registration_number: nil,
      vat_number: nil,
      website: nil,
      people: %{}
    }

    for i <- Builtin.all() do
      doc = %{"number" => "X-1", "title" => i.name, "version" => 1, "date" => "2026-12-10"}
      ctx = %{company: company, party: party, facts: @facts, vars: %{}, doc: doc}
      body = i.content["locales"]["en"]["body"]
      assert {:ok, md, []} = Render.fill(body, Render.data(i.content, ctx), "en")

      assert {:ok, %{pdf: "%PDF-" <> _ = pdf, pages: pages, fields: fields, sha256: sha}} =
               Render.pdf(md, meta())

      assert {:ok, %{pdf: ^pdf, sha256: ^sha}} = Render.pdf(md, meta())
      assert {:ok, %{sha256: other}} = Render.pdf(md, %{meta() | footer: "v2"})
      assert other != sha

      if i.audience == "customer" do
        assert pages > 1
        assert Enum.sort(Enum.uniq(for f <- fields, do: f["role"])) == ["owner", "party"]
        assert Enum.all?(fields, &(&1["page"] in 1..pages and &1["w"] > 0 and &1["x"] >= 0))
      else
        assert fields == []
      end
    end
  end

  test "a character no font has is an error that names it" do
    assert {:error, %{code: :invalid_input, message: m}} = Render.pdf("漢字", meta())
    assert m =~ "KET_RENDER_FONTS_DIR"
  end
end

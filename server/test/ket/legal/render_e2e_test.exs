defmodule Ket.Legal.RenderE2ETest do
  # The legal-pdf pipeline for real (22 §14.5): priv/runtime/render/legal.js on a sandbox workerd process lays every
  # built-in template out, twice to the same bytes. Needs workerd (the dev image has it; excluded otherwise).
  use ExUnit.Case, async: false

  @moduletag :workerd

  alias Ket.Legal.{Builtin, Render, Seal, Settings, Signature}
  alias Ket.Scripts.Runtime
  alias Ket.Test.LegalSigningFixture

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

  @tag :tmp_dir
  test "a rendered PDF is stamped and sealed as an update; OpenSSL verifies the seal", %{
    tmp_dir: dir
  } do
    md =
      "# Mutual NDA\n\nBoth keep secrets.\n\n{% signature \"party\" %}\n\n{% date_signed \"party\" %}\n"

    assert {:ok, md, []} = Render.fill(md, %{}, "en")
    assert {:ok, %{pdf: pdf, pages: 1, fields: [box, date]}} = Render.pdf(md, meta())
    assert {:ok, %{pages: [%{w: w, h: h}], missing: ["漢"]}} = Render.info(pdf, "Erika 漢")
    assert_in_delta w, 595, 1
    assert_in_delta h, 842, 1
    assert {:error, %{code: :invalid_input, message: m}} = Render.info("%PDF-1.7 nothing", "")
    assert m =~ "cannot be prepared for signing"

    {:ok, secret, _} = Seal.generate("Acme Ltd", 1)
    at = &%{page: &1["page"], x: &1["x"], y: &1["y"], w: &1["w"], h: &1["h"], kind: &1["kind"]}
    sig = %{"name" => "Erika Muster", "hand" => "note"}
    mark = Signature.mark(sig, "signature")

    input = %{
      id: String.duplicate("ab", 16),
      stamps: [
        Map.merge(at.(box), Map.put(mark, :note, "Erika Muster")),
        Map.put(at.(date), :text, "2027-01-15")
      ],
      marks: %{"lgs_1" => mark},
      certificate:
        Map.merge(meta(), %{
          id: String.duplicate("ab", 16),
          blocks: [%{t: "p", r: [%{f: "signature", w: "lgs_1", l: "lgs_1"}]}]
        }),
      seal: %{
        name: "Acme Ltd",
        reason: "Certificate",
        at: "D:20270115093000Z",
        size: Seal.size(secret)
      }
    }

    assert {:ok, %{update: update, missing: [], contents: %{at: at, length: n}}} =
             Render.stamp(pdf, input)

    signed = pdf <> update
    assert binary_part(signed, at - 1, n + 2) == "<" <> String.duplicate("0", n) <> ">"
    # the range the file declares is what gets signed
    rest = byte_size(signed) - at - n - 1
    [_, range] = Regex.run(~r/\/ByteRange ?\[([\d ]+)\]/, signed)

    assert range |> String.split() |> Enum.map(&String.to_integer/1) == [
             0,
             at - 1,
             at + n + 1,
             rest
           ]

    data = binary_part(signed, 0, at - 1) <> binary_part(signed, at + n + 1, rest)
    assert {out, 0} = LegalSigningFixture.openssl(Seal.sign(data, secret), data, dir)
    assert out =~ "Verification successful"
  end
end

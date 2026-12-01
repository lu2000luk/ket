defmodule Ket.AI.PromptTemplatingTest do
  # %{ket:prompts:<ref>} expansion (04 §15.1, owner item 3k): positions per format, escape, labels, ids, version
  # numbers, limits, modes and the vk allowlist.
  use Ket.RepoCase, async: false

  alias Ket.AI.{Prompts, PromptTemplating, PromptVersion}
  alias Ket.Tenancy

  @tone_id Ket.ID.generate("prm")
  @sk %{kind: :sk}

  defp v(id, n, text, type \\ "basic", model \\ nil),
    do: %PromptVersion{
      id: "pmv_#{n}",
      prompt_id: id,
      number: n,
      model: model,
      template: [%{"role" => "system", "content" => text}],
      prompt_type: type
    }

  defp snap(project_id \\ nil),
    do: %{
      project_id: project_id,
      prompts: %{
        {"tone", "production"} => v(@tone_id, 2, "Be brief."),
        {"tone", "staging"} => v(@tone_id, 3, "Be very brief."),
        {"support", "production"} => v(Ket.ID.generate("prm"), 1, "Hi", "managed", "oai/gpt")
      }
    }

  defp expand(format, body, opts \\ []) do
    PromptTemplating.expand(
      Keyword.get(opts, :mode, "on"),
      format,
      body,
      %{snap: Keyword.get(opts, :snap, snap()), auth: Keyword.get(opts, :auth, @sk)}
    )
  end

  defp chat(system, user \\ "hi"),
    do: %{
      "messages" => [
        %{"role" => "system", "content" => system},
        %{"role" => "user", "content" => user}
      ]
    }

  test "OpenAI Chat: system and developer text, string or parts; never user messages" do
    body = %{
      "messages" => [
        %{"role" => "system", "content" => "Rules: %{ket:prompts:tone} End."},
        %{
          "role" => "developer",
          "content" => [%{"type" => "text", "text" => "%{ket:prompts:tone@staging}"}]
        },
        %{"role" => "user", "content" => "%{ket:prompts:tone}"}
      ]
    }

    assert {:ok, out, ["tone@v2", "tone@v3"]} = expand(:oa_chat, body)
    assert [s, d, u] = out["messages"]
    assert s["content"] == "Rules: Be brief. End."
    assert [%{"text" => "Be very brief."}] = d["content"]
    assert u["content"] == "%{ket:prompts:tone}"
  end

  test "Responses instructions and input, Anthropic system, Gemini systemInstruction" do
    assert {:ok, r, ["tone@v2"]} =
             expand(:oa_resp, %{
               "instructions" => "%{ket:prompts:tone}",
               "input" => [
                 %{
                   "role" => "system",
                   "content" => [%{"type" => "input_text", "text" => "%{ket:prompts:tone}"}]
                 },
                 %{"role" => "user", "content" => "%{ket:prompts:tone}"}
               ]
             })

    assert r["instructions"] == "Be brief."

    assert [%{"content" => [%{"text" => "Be brief."}]}, %{"content" => "%{ket:prompts:tone}"}] =
             r["input"]

    assert {:ok, %{"system" => "Be brief."}, _} =
             expand(:an_msg, %{"system" => "%{ket:prompts:tone}", "messages" => []})

    blocks = [
      %{
        "type" => "text",
        "text" => "%{ket:prompts:tone}",
        "cache_control" => %{"type" => "ephemeral"}
      }
    ]

    assert {:ok, %{"system" => [b]}, _} = expand(:an_msg, %{"system" => blocks})

    assert b == %{
             "type" => "text",
             "text" => "Be brief.",
             "cache_control" => %{"type" => "ephemeral"}
           }

    assert {:ok, g, _} =
             expand(:gm_gen, %{
               "systemInstruction" => %{"parts" => [%{"text" => "A %{ket:prompts:tone}"}]},
               "contents" => [
                 %{"role" => "user", "parts" => [%{"text" => "%{ket:prompts:tone}"}]}
               ]
             })

    assert g["systemInstruction"] == %{"parts" => [%{"text" => "A Be brief."}]}
    assert [%{"parts" => [%{"text" => "%{ket:prompts:tone}"}]}] = g["contents"]
  end

  test "escape, id refs, one pass and no change without placeholders" do
    assert {:ok, out, []} = expand(:oa_chat, chat("Write %%{ket:prompts:tone} literally"))
    assert hd(out["messages"])["content"] == "Write %{ket:prompts:tone} literally"

    assert {:ok, out, ["tone@v2"]} = expand(:oa_chat, chat("%{ket:prompts:#{@tone_id}}"))
    assert hd(out["messages"])["content"] == "Be brief."

    # inserted text is not scanned again
    s = snap()
    s = put_in(s.prompts[{"tone", "production"}], v(@tone_id, 2, "%{ket:prompts:tone}"))
    assert {:ok, out, _} = expand(:oa_chat, chat("%{ket:prompts:tone}"), snap: s)
    assert hd(out["messages"])["content"] == "%{ket:prompts:tone}"

    body = chat("plain")
    assert {:ok, ^body, []} = expand(:oa_chat, body)
  end

  test "unknown, managed and malformed placeholders, limits and reject mode" do
    for {text, reason} <- [
          {"%{ket:prompts:nope}", "templating_unknown"},
          {"%{ket:prompts:tone@qa}", "templating_unknown"},
          {"%{ket:prompts:support}", "templating_managed"},
          {"%{ket:prompts:Bad Slug}", "templating_invalid"},
          {"%{ket:prompts:}", "templating_invalid"}
        ] do
      assert {:error, %{code: :invalid_input, details: %{reason: ^reason}}} =
               expand(:oa_chat, chat(text)),
             text
    end

    many = String.duplicate("%{ket:prompts:tone}", 17)

    assert {:error, %{details: %{reason: "templating_limit"}}} = expand(:oa_chat, chat(many))

    big = String.duplicate("x", 100_000)
    s = snap()
    s = put_in(s.prompts[{"tone", "production"}], v(@tone_id, 2, big))

    assert {:error, %{details: %{reason: "templating_limit"}}} =
             expand(:oa_chat, chat(String.duplicate("%{ket:prompts:tone}", 3)), snap: s)

    assert {:error, %{details: %{reason: "templating_rejected"}}} =
             expand(:oa_chat, chat("%{ket:prompts:tone}"), mode: "reject")

    assert {:ok, _, []} = expand(:oa_chat, chat("x", "%{ket:prompts:tone}"), mode: "reject")
  end

  test "a vk key includes only prompts its allowed models list" do
    vk = fn allowed -> %{kind: :vk, vk: %{allowed: MapSet.new(allowed)}} end

    assert {:error, %{code: :model_not_allowed}} =
             expand(:oa_chat, chat("%{ket:prompts:tone}"), auth: vk.([]))

    assert {:ok, _, ["tone@v2"]} =
             expand(:oa_chat, chat("%{ket:prompts:tone}"), auth: vk.(["ket/prompt:tone"]))

    assert {:ok, _, ["tone@v3"]} =
             expand(:oa_chat, chat("%{ket:prompts:tone@staging}"),
               auth: vk.(["ket/prompt:tone@staging"])
             )

    assert {:error, %{code: :model_not_allowed}} =
             expand(:oa_chat, chat("%{ket:prompts:tone}"), auth: vk.(["ket/prompt:tone@staging"]))

    # unknown prompts look the same as not allowed ones to a vk (no existence oracle)
    for ref <- ["nope", "prm_00000000000000000000000000"] do
      assert {:error, %{code: :model_not_allowed}} =
               expand(:oa_chat, chat("%{ket:prompts:#{ref}}"), auth: vk.(["ket/prompt:tone"]))
    end
  end

  test "@<n> reads a pinned version of the project" do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, _} =
      Prompts.create(p.id, %{slug: "tone", type: "basic", content: "One."}, "t")

    {:ok, _} = Prompts.create_version(p.id, "tone", %{content: "Two."}, "t")

    assert {:ok, out, ["tone@v1", "tone@v2"]} =
             expand(:oa_chat, chat("%{ket:prompts:tone@1} %{ket:prompts:tone@2}"),
               snap: %{project_id: p.id, prompts: %{}}
             )

    assert hd(out["messages"])["content"] == "One. Two."

    assert {:error, %{details: %{reason: "templating_unknown"}}} =
             expand(:oa_chat, chat("%{ket:prompts:tone@9}"),
               snap: %{project_id: p.id, prompts: %{}}
             )
  end
end

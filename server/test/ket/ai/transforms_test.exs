defmodule Ket.AI.TransformsTest do
  # Message transforms on the IR (04 §25.3): plan/validation, middle-out, truncate-tool-results, strip-images.
  use ExUnit.Case, async: true

  alias Ket.AI.{Transforms, Translate}

  defp ir(body) do
    {:ok, ir, _} = Translate.decode(%{format: :oa_chat, body: body})
    ir
  end

  defp lim(over), do: Map.merge(Transforms.limits(nil, :openai), over)
  defp big(tag, n \\ 1000), do: tag <> " " <> String.duplicate("x", n)

  test "plan: auto middle-out at context <= 8k, explicit lists, [] off, invalid entries refused" do
    assert {:ok, [{"middle-out", %{}}]} = Transforms.plan(nil, lim(%{context_window: 8192}))
    assert {:ok, []} = Transforms.plan(nil, lim(%{context_window: 128_000}))
    assert {:ok, []} = Transforms.plan(nil, lim(%{}))
    assert {:ok, []} = Transforms.plan([], lim(%{context_window: 4096}))

    assert {:ok, [{"truncate-tool-results", %{max_tokens: 50}}, {"middle-out", %{}}]} =
             Transforms.plan(
               [%{"id" => "truncate-tool-results", "max_tokens" => 50}, "middle-out"],
               lim(%{})
             )

    for bad <- ["middle-out", ["nope"], [%{"id" => "truncate-tool-results", "max_tokens" => 0}]] do
      assert {:error, %{code: :invalid_input, details: %{reason: "invalid_transforms"}}} =
               Transforms.plan(bad, lim(%{}))
    end

    assert :ok = Transforms.validate(["strip-images-if-unsupported"])
    assert {:error, _} = Transforms.validate(List.duplicate("middle-out", 9))
  end

  test "limits read the catalog row: context, vision, tokenizer family" do
    l =
      Transforms.limits(
        %{"context_window" => 4096, "capabilities" => ["tools"], "tokenizer" => "Claude"},
        :openai
      )

    assert %{context_window: 4096, vision: false, ratio: 30} = l
    assert %{vision: nil, ratio: 35} = Transforms.limits(nil, :openai)
    assert %{vision: true} = Transforms.limits(%{"capabilities" => ["vision"]}, :google)
  end

  test "middle-out keeps system, first user and last turn, drops the middle until it fits" do
    middle =
      for i <- 1..10,
          do: %{
            "role" => if(rem(i, 2) == 1, do: "assistant", else: "user"),
            "content" => big("m#{i}")
          }

    body = %{
      "model" => "x",
      "messages" =>
        [
          %{"role" => "system", "content" => "sys"},
          %{"role" => "user", "content" => big("first")}
        ] ++
          middle ++ [%{"role" => "user", "content" => big("last")}]
    }

    l = lim(%{context_window: 2000})
    {out, applied} = Transforms.run(ir(body), [{"middle-out", %{}}], l)

    assert applied == ["middle-out"]
    assert [{:text, "sys", _}] = out.system

    texts =
      Enum.map(out.messages, fn m -> m.content |> hd() |> elem(1) |> String.split(" ") |> hd() end)

    assert hd(texts) == "first" and List.last(texts) == "last"
    assert length(texts) < 12
    # the outermost middle turns survive, the centre goes first
    assert "m1" in texts and "m5" not in texts
    # prompt + reserve (min(1024, ctx/4) = 500) fits
    assert Transforms.estimate(out, l.ratio) + 500 <= 2000

    # already fits: nothing applied
    small = %{"model" => "x", "messages" => [%{"role" => "user", "content" => "hi"}]}
    assert {_, []} = Transforms.run(ir(small), [{"middle-out", %{}}], l)
    # no context window known: never applied
    assert {_, []} = Transforms.run(ir(body), [{"middle-out", %{}}], lim(%{}))
  end

  test "middle-out drops an assistant tool call together with its results" do
    call = %{
      "role" => "assistant",
      "content" => nil,
      "tool_calls" => [
        %{"id" => "c1", "type" => "function", "function" => %{"name" => "f", "arguments" => "{}"}}
      ]
    }

    body = %{
      "model" => "x",
      "messages" => [
        %{"role" => "user", "content" => big("first")},
        %{"role" => "assistant", "content" => big("a1")},
        call,
        %{"role" => "tool", "tool_call_id" => "c1", "content" => big("result", 3000)},
        %{"role" => "assistant", "content" => big("a2")},
        %{"role" => "user", "content" => big("last")}
      ]
    }

    {out, ["middle-out"]} =
      Transforms.run(ir(body), [{"middle-out", %{}}], lim(%{context_window: 2000}))

    roles = Enum.map(out.messages, & &1.role)

    has_use =
      Enum.any?(out.messages, fn m -> Enum.any?(m.content, &match?({:tool_use, _, _, _}, &1)) end)

    # a tool result never outlives its call (and vice versa)
    assert :tool in roles == has_use
    refute :tool in roles
  end

  test "truncate-tool-results caps each result, keeps UTF-8 valid" do
    body = %{
      "model" => "x",
      "messages" => [
        %{"role" => "user", "content" => "q"},
        %{
          "role" => "assistant",
          "tool_calls" => [
            %{
              "id" => "c1",
              "type" => "function",
              "function" => %{"name" => "f", "arguments" => "{}"}
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => "c1", "content" => String.duplicate("é", 5000)}
      ]
    }

    {out, applied} =
      Transforms.run(ir(body), [{"truncate-tool-results", %{max_tokens: 100}}], lim(%{}))

    assert applied == ["truncate-tool-results"]
    [{:tool_result, "c1", _, inner, _}] = List.last(out.messages).content
    text = Enum.map_join(inner, fn {:text, t, _} -> t end)
    assert String.valid?(text)
    assert text =~ "[truncated by Ket: 100 of about"
    assert byte_size(text) < 500

    # under the cap: unchanged
    assert {_, []} =
             Transforms.run(ir(body), [{"truncate-tool-results", %{max_tokens: 5000}}], lim(%{}))
  end

  test "strip-images-if-unsupported only when the catalog says no vision" do
    body = %{
      "model" => "x",
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "look"},
            %{"type" => "image_url", "image_url" => %{"url" => "https://example.com/a.png"}}
          ]
        }
      ]
    }

    t = [{"strip-images-if-unsupported", %{}}]
    {out, ["strip-images-if-unsupported"]} = Transforms.run(ir(body), t, lim(%{vision: false}))
    assert [{:text, "look", _}, {:text, "[image omitted]", _}] = hd(out.messages).content
    assert {_, []} = Transforms.run(ir(body), t, lim(%{vision: true}))
    assert {_, []} = Transforms.run(ir(body), t, lim(%{vision: nil}))
  end

  test "the transforms field never reaches the upstream body" do
    body = %{
      "model" => "x",
      "messages" => [%{"role" => "user", "content" => "hi"}],
      "transforms" => []
    }

    {out, []} = Transforms.run(ir(body), [], lim(%{}))

    {:ok, %{body: enc}} =
      Translate.encode(out, :oa_chat, %{api_type: :openai, upstream_model: "x", slug: "o"})

    refute Map.has_key?(enc, "transforms")
  end

  test "middle-out on many messages is not quadratic (centre-out, one pass)" do
    n = 40_000

    msgs =
      [%{"role" => "user", "content" => "first"}] ++
        for(i <- 1..n, do: %{"role" => "user", "content" => "m#{i}"}) ++
        [%{"role" => "user", "content" => "last"}]

    {out, ["middle-out"]} =
      Transforms.run(
        ir(%{"model" => "x", "messages" => msgs}),
        [{"middle-out", %{}}],
        lim(%{context_window: 2000})
      )

    texts = Enum.map(out.messages, fn %{content: [{:text, t, _}]} -> t end)
    assert hd(texts) == "first" and List.last(texts) == "last"
    assert length(texts) < 400
    # the outermost middle messages survive
    assert "m1" in texts and "m#{n}" in texts
    refute "m#{div(n, 2)}" in texts
  end

  test "truncate-tool-results leaves a media-only result alone (no notice, not applied)" do
    body = %{
      "model" => "x",
      "messages" => [
        %{"role" => "user", "content" => "q"},
        %{
          "role" => "assistant",
          "tool_calls" => [
            %{
              "id" => "c1",
              "type" => "function",
              "function" => %{"name" => "f", "arguments" => "{}"}
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => "c1", "content" => "short"}
      ]
    }

    ir = ir(body)
    [tool | rest] = Enum.reverse(ir.messages)

    content =
      Enum.map(tool.content, fn {:tool_result, id, name, inner, err} ->
        {:tool_result, id, name, inner ++ [{:image, %{url: "https://i.example/a.png"}, nil}], err}
      end)

    ir = %{ir | messages: Enum.reverse([%{tool | content: content} | rest])}

    assert {^ir, []} =
             Transforms.run(ir, [{"truncate-tool-results", %{max_tokens: 100}}], lim(%{}))
  end
end

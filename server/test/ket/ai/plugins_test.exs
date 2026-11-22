defmodule Ket.AI.PluginsTest do
  # The pure parts of the request plugins (04 §25.2, #163): parsing and validation, JSON repair, coercion and schema
  # checks, citation spans, and the per-format response and native-search helpers.
  use ExUnit.Case, async: true

  alias Ket.AI.Plugins
  alias Ket.AI.Plugins.{Healing, Web}

  describe "parse/1" do
    test "reads and removes plugins" do
      body = %{
        "model" => "m",
        "plugins" => [%{"id" => "web", "max_results" => 3}, %{"id" => "response-healing"}]
      }

      assert {:ok, pl, rest} = Plugins.parse(body)
      assert rest == %{"model" => "m"}
      assert pl.ids == ["response-healing", "web"]
      assert pl.web.max_results == 3
      assert pl.healing.retry == 1
      assert pl.file_parser == nil
    end

    test "no plugins, null, disabled" do
      assert {:ok, nil, %{"a" => 1}} = Plugins.parse(%{"a" => 1})
      assert {:ok, nil, %{}} = Plugins.parse(%{"plugins" => :null})

      assert {:ok, nil, %{}} =
               Plugins.parse(%{"plugins" => [%{"id" => "web", "enabled" => false}]})

      assert {:ok, nil, nil} = Plugins.parse(nil)
    end

    test "invalid entries are invalid_input" do
      for bad <- [
            [%{"id" => "nope"}],
            [%{"id" => "web", "max_results" => 0}],
            [%{"id" => "web", "web_search_options" => %{"search_context_size" => "huge"}}],
            [%{"id" => "file-parser", "pdf" => %{"engine" => "magic"}}],
            [%{"id" => "file-parser", "engine" => "ocr"}],
            [%{"id" => "response-healing", "retry" => 9}],
            ["web"],
            "web"
          ] do
        assert {:error, %{code: :invalid_input}} = Plugins.parse(%{"plugins" => bad}),
               inspect(bad)
      end
    end

    test "file-parser options (OpenRouter shape)" do
      assert {:ok, %{file_parser: %{engine: :pdf_text, max_pages: 2}}, _} =
               Plugins.parse(%{
                 "plugins" => [
                   %{"id" => "file-parser", "pdf" => %{"engine" => "pdf-text"}, "max_pages" => 2}
                 ]
               })
    end
  end

  describe "healing" do
    @schema %{
      "type" => "object",
      "properties" => %{"name" => %{"type" => "string"}, "stars" => %{"type" => "integer"}},
      "required" => ["name", "stars"]
    }

    defp heal(text, schema \\ @schema), do: Healing.heal(text, {:json_schema, schema})

    test "valid JSON stays as it is" do
      text = ~s({"name": "Ket", "stars": 5})
      assert {:ok, ^text} = heal(text)
    end

    test "fences, prose, trailing commas, unclosed values" do
      for text <- [
            "```json\n{\"name\": \"Ket\", \"stars\": 5,}\n```",
            "Sure! {\"name\": \"Ket\", \"stars\": 5} Hope it helps.",
            "{\"name\": \"Ket\", \"stars\": 5",
            "{\"stars\": 5, \"name\": \"Ket",
            "{\"name\": \"Ket\", \"stars\": 5, \"tags\": [\"a\", \"b\",]}"
          ] do
        assert {:ok, fixed} = heal(text), inspect(text)
        assert %{"name" => "Ket", "stars" => 5} = JSON.decode!(fixed)
      end
    end

    test "obvious types are coerced to the schema" do
      assert {:ok, fixed} = heal(~s({"name": "Ket", "stars": "5"}))
      assert JSON.decode!(fixed) == %{"name" => "Ket", "stars" => 5}

      assert {:ok, fixed} = heal(~s({"name": 7, "stars": 5}))
      assert JSON.decode!(fixed) == %{"name" => "7", "stars" => 5}
    end

    test "Python literals" do
      assert {:ok, fixed} = Healing.heal("{'a': True}" |> String.replace("'", "\""), :json_object)
      assert JSON.decode!(fixed) == %{"a" => true}
      assert {:ok, fixed} = Healing.repair(~s({"a": None, "b": False}))
      assert JSON.decode!(fixed) == %{"a" => nil, "b" => false}
    end

    test "unrepairable or schema-invalid answers" do
      assert {:error, "the answer is not JSON"} = heal("I do not know.")
      assert {:error, msg} = heal(~s({"name": "Ket"}))
      assert msg =~ "stars"
      assert {:error, _} = Healing.heal("[1, 2]", :json_object)
    end

    test "setup: json_object, schemas outside the subset only parse, pattern is dropped" do
      assert %{format: :json_object, retry: 1} = Healing.setup(%{retry: 1}, :json_object)
      assert nil == Healing.setup(%{retry: 1}, nil)

      assert %{format: {:json_schema, nil}} =
               Healing.setup(%{retry: 1}, {:json_schema, "x", %{"$ref" => "#/$defs/a"}, true})

      assert %{format: {:json_schema, %{"type" => "string"} = s}} =
               Healing.setup(
                 %{retry: 1},
                 {:json_schema, "x", %{"type" => "string", "pattern" => "(a+)+$"}, true}
               )

      refute Map.has_key?(s, "pattern")
    end

    test "setup keeps a property named pattern (only the keyword is dropped)" do
      schema = %{
        "type" => "object",
        "properties" => %{"pattern" => %{"type" => "string", "pattern" => "(a+)+$"}},
        "required" => ["pattern"],
        "additionalProperties" => false
      }

      %{format: {:json_schema, s} = f} =
        Healing.setup(%{retry: 1}, {:json_schema, "x", schema, true})

      assert %{"properties" => %{"pattern" => p}} = s
      refute Map.has_key?(p, "pattern")
      assert {:ok, _} = Healing.heal(~s({"pattern": "abc"}), f)
    end

    test "reask appends the failed answer and the correction" do
      ir = %Ket.AI.IR.Request{messages: [%{role: :user, content: [{:text, "hi", nil}]}]}
      %{messages: [_, a, u]} = Healing.reask(ir, "bad", "the answer is not JSON")
      assert a == %{role: :assistant, content: [{:text, "bad", nil}]}
      assert [{:text, msg, nil}] = u.content
      assert msg =~ "the answer is not JSON"
    end
  end

  describe "web" do
    @sources [
      %{title: "Ket docs", url: "https://ket.example/docs", snippet: "s1"},
      %{title: "Two", url: "https://mock.example/two", snippet: "s2"},
      %{title: "Three", url: "https://mock.example/three", snippet: "s3"}
    ]

    test "cites: markdown link, bare url, [n] marker, uncited" do
      text = "Read [ket.example](https://ket.example/docs) — see https://mock.example/two."
      [a, b, c] = Web.cites(text, @sources)
      link = "[ket.example](https://ket.example/docs)"
      assert {a.start_index, a.end_index} == {5, 5 + String.length(link)}
      start = String.length("Read #{link} — see ")

      assert {b.start_index, b.end_index} ==
               {start, start + String.length("https://mock.example/two")}

      assert {c.start_index, c.end_index} == {0, 0}

      [_, _, c] = Web.cites("as said in [3].", @sources)
      assert {c.start_index, c.end_index} == {11, 14}
    end

    test "inject adds one system text with numbered sources" do
      ir = Web.inject(%Ket.AI.IR.Request{system: [{:text, "be brief", nil}]}, @sources, "PROMPT")
      assert [{:text, "be brief", nil}, {:text, t, nil}] = ir.system
      assert t =~ "PROMPT"
      assert t =~ "[2] Two\nURL: https://mock.example/two\ns2"
    end

    test "query_text is the last user message" do
      ir = %Ket.AI.IR.Request{
        messages: [
          %{role: :user, content: [{:text, "first", nil}]},
          %{role: :assistant, content: [{:text, "x", nil}]},
          %{role: :user, content: [{:text, " latest news ", nil}]}
        ]
      }

      assert Web.query_text(ir) == "latest news"
      assert Web.query_text(%Ket.AI.IR.Request{}) == ""
    end

    test "query_text joins the user's text blocks with a space and keeps the tail" do
      msg = fn content -> %Ket.AI.IR.Request{messages: [%{role: :user, content: content}]} end
      doc = {:document, %{data: "x", mime: "application/pdf"}, nil}

      assert Web.query_text(msg.([{:text, "foo", nil}, doc, {:text, "The question", nil}])) ==
               "foo The question"

      long = String.duplicate("a", 500) <> " why?"
      q = Web.query_text(msg.([{:text, long, nil}]))
      assert String.length(q) == 400
      assert String.ends_with?(q, " why?")
    end

    test "native search per target" do
      o = %{max_results: 4, context_size: "high"}
      assert Web.native?(:openrouter, :oa_chat, "x")
      assert Web.native?(:anthropic, :an_msg, "x")
      assert Web.native?(:google, :gm_gen, "x")
      assert Web.native?(:openai, :oa_resp, "gpt")
      assert Web.native?(:openai, :oa_chat, "gpt-4o-search-preview")
      refute Web.native?(:openai, :oa_chat, "gpt-4o")

      assert %{"tools" => [%{"type" => "web_search", "search_context_size" => "high"}]} =
               Web.native(%{}, :openai, :oa_resp, o)

      assert %{"web_search_options" => %{"search_context_size" => "high"}} =
               Web.native(%{}, :openai, :oa_chat, o)

      assert %{"tools" => [%{"name" => "f"}, %{"type" => "web_search_20250305", "max_uses" => 4}]} =
               Web.native(%{"tools" => [%{"name" => "f"}]}, :anthropic, :an_msg, o)

      assert %{"tools" => [%{"google_search" => %{}}]} = Web.native(%{}, :google, :gm_gen, o)
    end

    test "attach and extract round-trip in every format" do
      cites = [
        %{url: "https://ket.example/docs", title: "Ket docs", start_index: 4, end_index: 8}
      ]

      bodies = %{
        oa_chat: %{
          "choices" => [
            %{"index" => 0, "message" => %{"role" => "assistant", "content" => "abc Ket! def"}}
          ]
        },
        oa_resp: %{
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "abc Ket! def"}]
            }
          ]
        },
        an_msg: %{"content" => [%{"type" => "text", "text" => "abc Ket! def"}]},
        gm_gen: %{"candidates" => [%{"content" => %{"parts" => [%{"text" => "abc Ket! def"}]}}]}
      }

      for {f, body} <- bodies do
        out = Web.attach(f, body, cites)
        assert Web.text(f, out) == "abc Ket! def"
        [c] = Web.extract(f, out)
        assert c.url == "https://ket.example/docs"
        assert c.title == "Ket docs"

        # Anthropic citations sit on the whole text block
        if f != :an_msg, do: assert({c.start_index, c.end_index} == {4, 8}, inspect(f))
      end

      assert [%{"citations" => [%{"cited_text" => "Ket!"}]}] =
               Web.attach(:an_msg, bodies.an_msg, cites)["content"]
    end

    test "put_text replaces the answer text" do
      assert Web.text(
               :oa_chat,
               Web.put_text(:oa_chat, %{"choices" => [%{"message" => %{"content" => "x"}}]}, "y")
             ) ==
               "y"

      an = %{
        "content" => [
          %{"type" => "thinking", "thinking" => "t"},
          %{"type" => "text", "text" => "a"},
          %{"type" => "text", "text" => "b"}
        ]
      }

      assert %{"content" => [%{"type" => "thinking"}, %{"type" => "text", "text" => "z"}]} =
               Web.put_text(:an_msg, an, "z")

      rs = %{
        "output" => [
          %{"type" => "message", "content" => [%{"type" => "output_text", "text" => "a"}]}
        ]
      }

      assert Web.text(:oa_resp, Web.put_text(:oa_resp, rs, "q")) == "q"
    end
  end

  describe "stream tap" do
    test "collects the text of an OpenAI Chat stream across chunk boundaries" do
      sse =
        ~s(data: {"choices":[{"index":0,"delta":{"content":"{\\"a\\":"}}]}\n\n) <>
          ~s(data: {"choices":[{"index":0,"delta":{"content":" 1"}}]}\n\ndata: [DONE]\n\n)

      {a, b} = String.split_at(sse, 37)
      t = :oa_chat |> Plugins.tap_new() |> Plugins.tap_feed(a) |> Plugins.tap_feed(b)

      run = %{sources: nil, healing: %{retry: 0, format: :json_object}}
      {out, healed} = Plugins.stream_events(run, t)
      out = IO.iodata_to_binary(out)
      assert healed
      assert out =~ "event: ket.healing"

      assert %{"healed" => true, "valid" => true, "object" => %{"a" => 1}} =
               out |> String.split("data: ") |> List.last() |> JSON.decode!()
    end

    @heal_run %{sources: nil, healing: %{retry: 0, format: :json_object}}

    test "a last event without its blank line is flushed at the end" do
      t =
        :oa_chat
        |> Plugins.tap_new()
        |> Plugins.tap_feed(
          ~s(data: {"choices":[{"index":0,"delta":{"content":"{\\"a\\": 1}"}}]})
        )

      {out, false} = Plugins.stream_events(@heal_run, t)
      assert IO.iodata_to_binary(out) =~ ~s("valid":true)
    end

    test "no answer text sends no ket.healing; an over-cap answer is not healed" do
      t = :oa_chat |> Plugins.tap_new() |> Plugins.tap_feed("data: [DONE]\n\n")
      assert {[[], []], false} = Plugins.stream_events(@heal_run, t)

      big = "{" <> String.duplicate("a", 1_100_000)
      ev = JSON.encode!(%{"choices" => [%{"index" => 0, "delta" => %{"content" => big}}]})
      t = :oa_chat |> Plugins.tap_new() |> Plugins.tap_feed("data: " <> ev <> "\n\n")
      {out, false} = Plugins.stream_events(@heal_run, t)
      assert IO.iodata_to_binary(out) =~ "too long to heal"
    end
  end
end

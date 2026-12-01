defmodule Ket.AI.TranslateTest do
  # The translation matrix of 04 §5.3 / §5.4 (§21): every request case of fixtures/ai/translate/request/<from>/ is
  # translated to every other format and compared with its golden expectation; every upstream response of
  # response/<egress>/ and every upstream stream of stream/<egress>/ (plus the recorded streams in
  # bench/fixtures/ai/stream) is rendered in every other ingress format and compared with its golden file.
  # `KET_GOLDEN_UPDATE=1` rewrites the expectations (review the diff). Generated ids and timestamps are normalized.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Ket.AI.{IR, ParamMatrix, Translate}
  alias Ket.AI.IR.Request
  alias Ket.AI.Translate.OAChat
  alias Ket.AI.Translate.Stream, as: TStream
  alias Mix.Tasks.Ket.Gen.AiParams

  @dir Path.expand("../../fixtures/ai/translate", __DIR__)
  @recorded Path.expand("../../../../bench/fixtures/ai/stream", __DIR__)
  @formats [:oa_chat, :oa_resp, :an_msg, :gm_gen]
  @update System.get_env("KET_GOLDEN_UPDATE") == "1"

  # the default target per egress format; a case may override it with "targets"
  @targets %{
    "oa_chat" => %{"api_type" => "openai", "model" => "gpt-4.1"},
    "oa_resp" => %{"api_type" => "openai", "model" => "gpt-5.5"},
    "an_msg" => %{"api_type" => "anthropic", "model" => "claude-sonnet-5-5"},
    "gm_gen" => %{"api_type" => "google", "model" => "gemini-3-flash"}
  }
  @api_types %{
    "openai" => :openai,
    "openrouter" => :openrouter,
    "anthropic" => :anthropic,
    "google" => :google
  }
  @modes %{"strict" => :strict, "lenient" => :lenient, "strict_params" => :strict_params}

  # --- golden: requests ---------------------------------------------------------------------------------------------

  for from <- @formats,
      path <- Path.wildcard(Path.join([@dir, "request", "#{from}", "*.json"])) do
    @from from
    @path path
    test "request #{from}/#{Path.basename(path, ".json")} → every other format" do
      golden(@path, fn c ->
        for to <- @formats, to != @from, into: %{}, do: {"#{to}", request_cell(c, @from, to)}
      end)
    end
  end

  defp request_cell(c, from, to) do
    t = Map.merge(@targets["#{to}"], get_in(c, ["targets", "#{to}"]) || %{})
    # "capabilities": the catalog row's (04 §25.5 per-target checks); absent = no row
    target = %{
      api_type: @api_types[t["api_type"]],
      upstream_model: t["model"],
      slug: "prv",
      capabilities: t["capabilities"]
    }

    mode = @modes[c["mode"] || "strict"]

    case Translate.request(req(from, c), to, target, mode) do
      {:ok, %{body: body, notes: notes}} -> %{"body" => json(body), "notes" => json(notes)}
      {:error, e} -> %{"error" => Atom.to_string(e.code), "message" => e.message}
    end
  end

  defp req(:gm_gen, c),
    do: %{
      format: :gm_gen,
      model: c["path_model"] || "gem/gemini",
      stream: c["stream"] == true,
      body: nil,
      raw: IR.json(c["input"])
    }

  defp req(from, c),
    do: %{
      format: from,
      model: c["input"]["model"],
      stream: c["input"]["stream"] == true,
      body: c["input"]
    }

  # --- golden: responses --------------------------------------------------------------------------------------------

  for egress <- @formats,
      path <- Path.wildcard(Path.join([@dir, "response", "#{egress}", "*.json"])) do
    @egress egress
    @path path
    test "response #{egress}/#{Path.basename(path, ".json")} → every ingress format" do
      golden(@path, fn c ->
        raw = IR.json(c["input"])

        for to <- @formats, to != @egress, into: %{} do
          {:ok, out} = Translate.response(@egress, to, raw)
          {"#{to}", out |> IO.iodata_to_binary() |> JSON.decode!() |> normalize()}
        end
      end)
    end
  end

  # --- golden: streams ----------------------------------------------------------------------------------------------

  @streams (for egress <- @formats do
              # inputs are `<case>.sse`; expectations are `<case>.<ingress>.sse`
              mine =
                [@dir, "stream", "#{egress}", "*.sse"]
                |> Path.join()
                |> Path.wildcard()
                |> Enum.reject(&String.contains?(Path.basename(&1, ".sse"), "."))

              recorded = Path.join(@recorded, "#{egress}.sse")

              {egress,
               [{"recorded", recorded} | Enum.map(mine, &{Path.basename(&1, ".sse"), &1})]}
            end)

  for {egress, cases} <- @streams, {name, path} <- cases, to <- @formats, to != egress do
    @egress egress
    @path path
    @to to
    @expected Path.join([@dir, "stream", "#{egress}", "#{name}.#{to}.sse"])
    test "stream #{egress}/#{name} → #{to}" do
      out = translate_stream(@egress, @to, [File.read!(@path)])
      events = parse_sse(out)

      if @update do
        File.mkdir_p!(Path.dirname(@expected))
        File.write!(@expected, render_sse(events))
      else
        assert events == parse_sse(File.read!(@expected)),
               "#{@expected} differs (KET_GOLDEN_UPDATE=1 rewrites it)"
      end
    end
  end

  defp translate_stream(from, to, chunks) do
    {out, s} =
      Enum.reduce(chunks, {[], TStream.new(from, to, "air_test")}, fn c, {acc, s} ->
        {o, s} = TStream.feed(s, c)
        {[acc, o], s}
      end)

    {tail, _} = TStream.finish(s)
    IO.iodata_to_binary([out, tail])
  end

  defp parse_sse(bin) do
    bin
    |> String.replace("\r\n", "\n")
    |> String.split("\n\n", trim: true)
    |> Enum.map(fn frame ->
      lines = String.split(frame, "\n")

      event =
        Enum.find_value(lines, fn
          "event: " <> e -> e
          _ -> nil
        end)

      data =
        lines
        |> Enum.flat_map(fn
          "data: " <> d -> [d]
          _ -> []
        end)
        |> Enum.join("\n")

      %{
        "event" => event,
        "data" => if(data == "[DONE]", do: data, else: normalize(JSON.decode!(data)))
      }
    end)
  end

  defp render_sse(events) do
    Enum.map_join(events, fn %{"event" => e, "data" => d} ->
      data = if d == "[DONE]", do: d, else: JSON.encode!(d)
      if e, do: "event: #{e}\ndata: #{data}\n\n", else: "data: #{data}\n\n"
    end)
  end

  property "a translated stream is the same for any split of the upstream bytes" do
    for {egress, [{_, path} | _]} <- @streams, to <- @formats, to != egress do
      bin = File.read!(path)
      whole = parse_sse(translate_stream(egress, to, [bin]))

      check all(cuts <- uniq_list_of(integer(0..byte_size(bin)), max_length: 6), max_runs: 15) do
        assert parse_sse(translate_stream(egress, to, split(bin, Enum.sort(cuts)))) == whole
      end
    end
  end

  defp split(bin, cuts) do
    {parts, last, _} =
      Enum.reduce(cuts, {[], bin, 0}, fn cut, {acc, rest, at} ->
        n = cut - at
        <<head::binary-size(^n), tail::binary>> = rest
        {[head | acc], tail, cut}
      end)

    Enum.reverse([last | parts])
  end

  # --- golden plumbing ----------------------------------------------------------------------------------------------

  defp golden(path, fun) do
    c = path |> File.read!() |> JSON.decode!()
    got = normalize(fun.(c))

    if @update do
      File.write!(path, pretty(Map.put(c, "expect", got)))
    else
      assert c["expect"] == got, "#{path} differs (KET_GOLDEN_UPDATE=1 rewrites it)"
    end
  end

  defp json(term), do: term |> IR.json() |> JSON.decode!()

  defp pretty(map), do: Jason.encode!(map, pretty: true) <> "\n"

  @id ~r/^(fc_)?(call|toolu|msg|resp|rs|fc|chatcmpl)_[0-9a-f]{24}$/

  defp normalize(%{} = m) do
    Map.new(m, fn
      {k, v} when k in ["created", "created_at", "mock_ts"] and is_integer(v) -> {k, 0}
      {k, v} -> {k, normalize(v)}
    end)
  end

  defp normalize(l) when is_list(l), do: Enum.map(l, &normalize/1)

  defp normalize(s) when is_binary(s) do
    case Regex.run(@id, s) do
      [_, fc, prefix] -> "#{fc}#{prefix}_*"
      nil -> s
    end
  end

  defp normalize(v), do: v

  # --- round trip (§21: OA → IR → OA is identity for supported features) --------------------------------------------

  defp text_gen, do: string(:alphanumeric, min_length: 1, max_length: 12)

  defp user_msg do
    gen all(t <- text_gen(), parts <- boolean(), t2 <- text_gen()) do
      content =
        if parts,
          do: [
            %{"type" => "text", "text" => t},
            %{"type" => "image_url", "image_url" => %{"url" => "https://x.test/#{t2}.png"}}
          ],
          else: t

      %{"role" => "user", "content" => content}
    end
  end

  defp tool_turn do
    gen all(id <- text_gen(), city <- text_gen(), out <- text_gen()) do
      [
        %{
          "role" => "assistant",
          "content" => :null,
          "tool_calls" => [
            %{
              "id" => "call_" <> id,
              "type" => "function",
              "function" => %{
                "name" => "get_weather",
                "arguments" => JSON.encode!(%{"city" => city})
              }
            }
          ]
        },
        %{"role" => "tool", "tool_call_id" => "call_" <> id, "content" => out}
      ]
    end
  end

  property "OA chat → IR → OA chat is identity for supported features" do
    check all(
            sys <- text_gen(),
            turns <-
              list_of(one_of([map(user_msg(), &[&1]), tool_turn()]), min_length: 1, max_length: 4),
            temp <- one_of([constant(nil), float(min: 0.0, max: 1.0)]),
            max <- one_of([constant(nil), integer(1..4000)]),
            effort <- member_of([nil, "low", "medium", "high"])
          ) do
      body =
        %{
          "model" => "m",
          "messages" => [%{"role" => "system", "content" => sys} | List.flatten(turns)],
          "tools" => [
            %{
              "type" => "function",
              "function" => %{"name" => "get_weather", "parameters" => %{"type" => "object"}}
            }
          ],
          "temperature" => temp,
          "max_tokens" => max,
          "reasoning" => if(effort, do: %{"effort" => effort}),
          "plugins" => [%{"id" => "web"}]
        }
        |> IR.compact()

      {ir, []} = OAChat.decode_request(body)
      assert OAChat.encode_request(ir, %{api_type: :openrouter, flags: nil}) == body
    end
  end

  # --- format choice, modes, parameter matrix -----------------------------------------------------------------------

  test "pick_format: passthrough when served, else the target's first translatable format" do
    assert Translate.pick_format(:an_msg, [:oa_chat, :oa_resp, :an_msg]) == :an_msg
    assert Translate.pick_format(:gm_gen, [:oa_chat, :oa_resp, :an_msg]) == :oa_chat
    assert Translate.pick_format(:oa_chat, [:an_msg]) == :an_msg
    assert Translate.pick_format(:oa_chat, [:oa_embed]) == nil
  end

  test "ket-translation modes (OD-64: lenient by default only for ket.auto)" do
    assert Translate.mode(nil, "oai/gpt") == :strict
    assert Translate.mode(nil, "ket.auto") == :lenient
    assert Translate.mode("strict", "ket.auto") == :strict
    assert Translate.mode("lenient", "x") == :lenient
    assert Translate.mode("strict-params", "x") == :strict_params
  end

  test "parameter matrix: later rows win, efforts clamp to the nearest listed level" do
    opus = ParamMatrix.flags(:anthropic, "claude-opus-5-5")
    assert opus.sampling == [:stop]
    assert opus.thinking_required and not opus.forced_tool_choice
    assert opus.effort_levels == [:low, :medium, :high, :xhigh, :max]

    old = ParamMatrix.flags(:anthropic, "claude-3-7-sonnet")
    assert old.budget_tokens and old.effort_levels == [] and :temperature in old.sampling

    assert ParamMatrix.flags(:google, "gemini-2.5-pro").thinking_required

    assert ParamMatrix.flags(:google, "gemini-3-flash").effort_levels == [
             :minimal,
             :low,
             :medium,
             :high
           ]

    assert ParamMatrix.flags(:openrouter, "anthropic/claude-opus-5-5").forced_tool_choice

    assert ParamMatrix.clamp_effort(:minimal, [:low, :medium, :high]) == :low
    assert ParamMatrix.clamp_effort(:max, [:low, :high]) == :high
    assert ParamMatrix.clamp_effort(:medium, [:low, :high]) == :high
    assert ParamMatrix.clamp_effort(:medium, []) == nil
    assert ParamMatrix.effort_for_budget(9_000) == :medium
  end

  defp ir(fields),
    do:
      struct(
        Request,
        Map.merge(
          %{model: "m", messages: [%{role: :user, content: [{:text, "hi", nil}]}]},
          fields
        )
      )

  defp target(type, model), do: %{api_type: type, upstream_model: model, slug: "prv"}

  test "adjust: sampling dropped (strict-params / require_parameters refuse), efforts clamped" do
    t = target(:anthropic, "claude-opus-5-5")

    ir =
      ir(%{
        sampling: %{temperature: 0.2, top_p: 0.9, stop: ["x"]},
        reasoning: %{effort: :minimal, max_tokens: nil, summary: nil, exclude: nil}
      })

    assert {:ok, out, notes} = Translate.adjust(ir, :oa_chat, :an_msg, t, :strict)
    assert out.sampling == %{stop: ["x"]}
    assert notes.dropped == ["temperature", "top_p"]
    assert out.reasoning.effort == :low
    assert notes.clamped == ["reasoning_effort=low"]

    assert {:error, %{code: :unsupported_feature}} =
             Translate.adjust(ir, :oa_chat, :an_msg, t, :strict_params)

    assert {:error, _} =
             Translate.adjust(%{ir | require_parameters: true}, :oa_chat, :an_msg, t, :lenient)

    # OpenRouter enforces require_parameters itself
    {:ok, out, _} =
      Translate.adjust(ir, :gm_gen, :oa_chat, target(:openrouter, "a/b"), :strict_params)

    assert out.require_parameters
  end

  test "adjust: thinking off on a thinking-required model becomes the lowest effort; budgets ↔ efforts" do
    none = %{effort: :none, max_tokens: nil, summary: nil, exclude: nil}

    {:ok, out, notes} =
      Translate.adjust(
        ir(%{reasoning: none}),
        :oa_chat,
        :an_msg,
        target(:anthropic, "claude-opus-5-5"),
        :strict
      )

    assert out.reasoning.effort == :low and notes.clamped == ["reasoning_effort=low"]

    {:ok, out, notes} =
      Translate.adjust(
        ir(%{reasoning: none}),
        :oa_chat,
        :an_msg,
        target(:anthropic, "claude-3-7-sonnet"),
        :strict
      )

    assert out.reasoning.effort == :none and notes.clamped == []

    budget = %{effort: nil, max_tokens: 9_000, summary: nil, exclude: nil}

    {:ok, out, notes} =
      Translate.adjust(
        ir(%{reasoning: budget}),
        :an_msg,
        :gm_gen,
        target(:google, "gemini-3-pro"),
        :strict
      )

    assert out.reasoning == %{budget | effort: :high, max_tokens: nil}
    assert notes.clamped == ["reasoning.max_tokens=high"]

    high = %{effort: :high, max_tokens: nil, summary: nil, exclude: nil}

    {:ok, out, _} =
      Translate.adjust(
        ir(%{reasoning: high}),
        :oa_chat,
        :gm_gen,
        target(:google, "gemini-2.5-flash"),
        :strict
      )

    assert out.reasoning.max_tokens == ParamMatrix.budget(:high) and out.reasoning.effort == nil
  end

  test "parameter matrix: per-model effort levels and defaults from the vendors' docs" do
    lv = &ParamMatrix.flags(&1, &2).effort_levels
    df = &ParamMatrix.flags(&1, &2).default_effort

    assert lv.(:openai, "gpt-5") == [:minimal, :low, :medium, :high]

    assert lv.(:openai, "gpt-5.1") == [:none, :low, :medium, :high] and
             df.(:openai, "gpt-5.1") == :none

    assert lv.(:openai, "gpt-5.2") == [:none, :low, :medium, :high, :xhigh]
    assert lv.(:openai, "gpt-5-pro") == [:high]
    assert :max in lv.(:openai, "gpt-6-sol") and df.(:openai, "gpt-6-sol") == :medium
    # a model the docs do not list: every level is passed through
    assert lv.(:openai, "gpt-5.9-new") == ParamMatrix.efforts()
    assert lv.(:openai, "gpt-4o") == []
    assert lv.(:openai, "grok-4.7") == [:low, :medium, :high, :xhigh]

    assert lv.(:anthropic, "claude-haiku-5-5") == [:low, :medium, :high, :xhigh, :max]
    assert df.(:anthropic, "claude-haiku-5-5") == :medium

    assert df.(:anthropic, "claude-opus-5-5") == :medium and
             df.(:anthropic, "claude-opus-5") == :high

    assert lv.(:anthropic, "claude-opus-4-6") == [:low, :medium, :high, :max]
    # Sonnet 4.5 and Haiku 4.5 reject effort: thinking budgets only
    assert lv.(:anthropic, "claude-sonnet-4-5") == [] and
             lv.(:anthropic, "claude-haiku-4-5") == []

    assert ParamMatrix.flags(:anthropic, "claude-sonnet-5-5").thinking_required

    assert lv.(:google, "gemini-3.1-flash-lite") == [:minimal, :low, :medium, :high]
    assert df.(:google, "gemini-3.1-flash-lite") == :minimal
    assert lv.(:google, "gemini-4-neon") == [:low, :medium, :high, :xhigh]
    assert lv.(:google, "gemini-9") == ParamMatrix.efforts()

    # the catalog row's levels and default replace the matrix's; an empty or unknown list does not
    c = %{"effort_levels" => ["low", "high", "bogus"], "default_effort" => "high"}

    assert %{effort_levels: [:low, :high], default_effort: :high} =
             ParamMatrix.flags(:openai, "gpt-5", c)

    assert ParamMatrix.levels(:openai, "gpt-5", %{"effort_levels" => []}) == lv.(:openai, "gpt-5")
    assert ParamMatrix.levels(:openai, "gpt-5", nil) == lv.(:openai, "gpt-5")
  end

  test "check_body: a passthrough effort is clamped to the target's levels, refused under strict-params" do
    levels = [:none, :low, :medium, :high, :xhigh]

    assert {:ok, %{"reasoning_effort" => "xhigh"}, "reasoning_effort=xhigh"} =
             ParamMatrix.check_body(
               %{"reasoning_effort" => "max"},
               :oa_chat,
               levels,
               false,
               "gpt-5.2"
             )

    assert {:ok, %{"reasoning" => %{"effort" => "low", "summary" => "auto"}},
            "reasoning_effort=low"} =
             ParamMatrix.check_body(
               %{"reasoning" => %{"effort" => "minimal", "summary" => "auto"}},
               :oa_resp,
               levels,
               false,
               "gpt-5.2"
             )

    assert {:ok, %{"output_config" => %{"effort" => "high"}}, "reasoning_effort=high"} =
             ParamMatrix.check_body(
               %{"output_config" => %{"effort" => "max"}},
               :an_msg,
               [:low, :medium, :high],
               false,
               "claude-opus-4-5"
             )

    assert {:error, %{code: :invalid_input, message: msg}} =
             ParamMatrix.check_body(
               %{"reasoning_effort" => "max"},
               :oa_chat,
               levels,
               true,
               "gpt-5.2"
             )

    assert msg =~ "gpt-5.2" and msg =~ "xhigh"

    # listed, absent, unknown models (every level) and budget-only models (no levels) pass unchanged
    for {body, lv} <- [
          {%{"reasoning_effort" => "low"}, levels},
          {%{"model" => "x"}, levels},
          {%{"reasoning_effort" => "max"}, ParamMatrix.efforts()},
          {%{"reasoning_effort" => "max"}, []},
          {%{"reasoning" => "odd"}, levels}
        ],
        do: assert({:ok, ^body, nil} = ParamMatrix.check_body(body, :oa_chat, lv, true, "m"))

    assert {:ok, %{"x" => 1}, nil} =
             ParamMatrix.check_body(%{"x" => 1}, :gm_gen, levels, true, "m")
  end

  test "adjust: an effort the target does not list is clamped, or invalid_input under strict-params" do
    max = ir(%{reasoning: %{effort: :max, max_tokens: nil, summary: nil, exclude: nil}})
    t = target(:openai, "gpt-5.2")

    assert {:ok, out, notes} = Translate.adjust(max, :an_msg, :oa_chat, t, :strict)
    assert out.reasoning.effort == :xhigh and notes.clamped == ["reasoning_effort=xhigh"]

    assert {:error, %{code: :invalid_input}} =
             Translate.adjust(max, :an_msg, :oa_chat, t, :strict_params)

    # a listed effort passes strict-params
    assert {:ok, %{reasoning: %{effort: :max}}, %{clamped: []}} =
             Translate.adjust(
               max,
               :oa_chat,
               :an_msg,
               target(:anthropic, "claude-opus-5-5"),
               :strict_params
             )

    # the catalog row's levels win over the matrix
    t = Map.put(t, :catalog, %{"effort_levels" => ["low", "medium"]})

    assert {:ok, %{reasoning: %{effort: :medium}}, _} =
             Translate.adjust(max, :an_msg, :oa_chat, t, :lenient)
  end

  test "encode: each format's effort field, xhigh and max included" do
    r = &%{effort: &1, max_tokens: nil, summary: nil, exclude: nil}

    enc = fn e, to, t ->
      Translate.request_ir(
        ir(%{reasoning: r.(e)}),
        [],
        %{format: :oa_chat, stream: false},
        to,
        t,
        :strict
      )
    end

    assert {:ok, %{body: %{"reasoning_effort" => "xhigh"}}} =
             enc.(:xhigh, :oa_chat, target(:openai, "gpt-5.2"))

    assert {:ok, %{body: %{"reasoning" => %{"effort" => "max"}}}} =
             enc.(:max, :oa_resp, target(:openai, "gpt-6-sol"))

    assert {:ok,
            %{
              body: %{
                "thinking" => %{"type" => "adaptive"},
                "output_config" => %{"effort" => "max"}
              }
            }} =
             enc.(:max, :an_msg, target(:anthropic, "claude-opus-5-5"))

    # budget-only Claude: the effort becomes budget_tokens, no output_config.effort
    assert {:ok, %{body: %{"thinking" => %{"type" => "enabled", "budget_tokens" => _}} = b}} =
             enc.(:high, :an_msg, target(:anthropic, "claude-sonnet-4-5"))

    refute Map.has_key?(b, "output_config")

    assert {:ok,
            %{body: %{"generationConfig" => %{"thinkingConfig" => %{"thinkingLevel" => "xhigh"}}}}} =
             enc.(:xhigh, :gm_gen, target(:google, "gemini-4-neon"))

    assert {:ok,
            %{body: %{"generationConfig" => %{"thinkingConfig" => %{"thinkingBudget" => 16_384}}}}} =
             enc.(:high, :gm_gen, target(:google, "gemini-2.5-flash"))
  end

  test "adjust: forced tool_choice on a model that rejects it (strict → 400, lenient → auto + strict tools)" do
    tool = %{
      name: "f",
      description: nil,
      parameters: %{"type" => "object"},
      strict: nil,
      cache: nil
    }

    ir = ir(%{tools: [tool], tool_choice: {:tool, "f"}})
    t = target(:anthropic, "claude-opus-5-5")

    assert {:error, %{code: :unsupported_feature}} =
             Translate.adjust(ir, :oa_chat, :an_msg, t, :strict)

    {:ok, out, notes} = Translate.adjust(ir, :oa_chat, :an_msg, t, :lenient)
    assert out.tool_choice == :auto
    assert [%{strict: true}] = out.tools
    assert notes.clamped == ["tool_choice=auto"]

    assert {:ok, %{tool_choice: {:tool, "f"}}, _} =
             Translate.adjust(
               ir,
               :oa_chat,
               :an_msg,
               target(:anthropic, "claude-sonnet-5-5"),
               :strict
             )
  end

  test "adjust: lossy features are 400 in strict and dropped with a warning in lenient" do
    audio =
      ir(%{
        messages: [
          %{role: :user, content: [{:text, "hi", nil}, {:audio, %{data: "AA==", format: "wav"}}]}
        ]
      })

    t = target(:anthropic, "claude-sonnet-5-5")

    assert {:error, %{code: :unsupported_feature}} =
             Translate.adjust(audio, :oa_chat, :an_msg, t, :strict)

    {:ok, out, notes} = Translate.adjust(audio, :oa_chat, :an_msg, t, :lenient)
    assert [%{content: [{:text, "hi", nil}]}] = out.messages
    assert notes.warnings == ["dropped=audio_input"]

    files = ir(%{messages: [%{role: :user, content: [{:document, %{file_id: "file-1"}, nil}]}]})

    assert {:error, _} =
             Translate.adjust(
               files,
               :oa_chat,
               :gm_gen,
               target(:google, "gemini-3-flash"),
               :strict
             )

    server = ir(%{server_tools: [{:an_msg, %{"type" => "web_search_20250305"}}]})
    assert {:ok, _, _} = Translate.adjust(server, :an_msg, :an_msg, t, :strict)

    assert {:error, _} =
             Translate.adjust(server, :an_msg, :oa_chat, target(:openai, "gpt-4.1"), :strict)

    assert {:error, _} =
             Translate.adjust(
               ir(%{n: 2}),
               :oa_chat,
               :gm_gen,
               target(:google, "gemini-3-flash"),
               :strict
             )
  end

  test "adjust: mid-conversation system messages merge where the target has none (ket-warning system_merged)" do
    msgs = [
      %{role: :user, content: [{:text, "a", nil}]},
      %{role: :system, content: [{:text, "be brief", nil}]}
    ]

    ir = ir(%{system: [{:text, "top", nil}], messages: msgs})

    {:ok, out, notes} =
      Translate.adjust(ir, :oa_chat, :gm_gen, target(:google, "gemini-3-flash"), :strict)

    assert out.system == [{:text, "top", nil}, {:text, "be brief", nil}]
    assert notes.warnings == ["system_merged"]

    {:ok, out, notes} =
      Translate.adjust(ir, :oa_chat, :an_msg, target(:anthropic, "claude-sonnet-5-5"), :strict)

    assert length(out.messages) == 2 and notes.warnings == []

    {:ok, _, notes} =
      Translate.adjust(ir, :oa_chat, :an_msg, target(:anthropic, "claude-3-7-sonnet"), :strict)

    assert notes.warnings == ["system_merged"]
  end

  test "malformed client bodies are 400, never a crash" do
    for body <- [
          %{"messages" => [%{"role" => "tool"}]},
          %{"messages" => [%{"role" => "user", "content" => 5}]},
          %{"messages" => [1]}
        ] do
      assert {:error, %{code: :invalid_input}} =
               Translate.request(
                 %{format: :oa_chat, model: "m", stream: false, body: body},
                 :an_msg,
                 target(:anthropic, "x"),
                 :strict
               )
    end

    assert {:error, %{code: :invalid_input}} =
             Translate.request(
               %{format: :gm_gen, model: "m", stream: false, body: nil, raw: "[]"},
               :an_msg,
               target(:anthropic, "x"),
               :strict
             )
  end

  test "upstream errors keep the provider's message and status in the ingress envelope" do
    raw = ~s({"type":"error","error":{"type":"invalid_request_error","message":"bad thing"}})

    out =
      raw
      |> then(&Translate.error(:an_msg, :oa_chat, 400, &1, "air_1"))
      |> IO.iodata_to_binary()
      |> JSON.decode!()

    assert %{
             "error" => %{
               "message" => "provider (an_msg): bad thing",
               "type" => "invalid_request_error"
             }
           } = out

    out =
      Translate.error(:oa_chat, :gm_gen, 429, ~s({"error":{"message":"slow down"}}), "air_1")
      |> IO.iodata_to_binary()

    assert %{"error" => %{"code" => 429, "status" => "RESOURCE_EXHAUSTED"}} = JSON.decode!(out)
  end

  test "count_tokens translates to the target's endpoint and back" do
    req = %{
      format: :an_msg,
      model: "m",
      stream: false,
      op: :count_tokens,
      body: %{
        "model" => "m",
        "system" => "s",
        "messages" => [%{"role" => "user", "content" => "hi"}]
      }
    }

    {:ok, body} = Translate.count_request(req, :gm_gen, target(:google, "gemini-3-flash"))

    assert %{
             "generateContentRequest" => %{
               "model" => "models/gemini-3-flash",
               "contents" => [_],
               "systemInstruction" => _
             }
           } = body

    assert {:ok, out} = Translate.count_response(:gm_gen, :an_msg, ~s({"totalTokens":12}))
    assert JSON.decode!(IO.iodata_to_binary(out)) == %{"input_tokens" => 12}
  end

  test "accepts?: the egress format, the matrix flags and the catalog row decide multimodal inputs (§25.5)" do
    gem = %{api_type: :google, upstream_model: "gemini-2.5-flash", slug: "g"}
    gpt = %{api_type: :openai, upstream_model: "gpt-4.1", slug: "o"}
    orr = %{api_type: :openrouter, upstream_model: "x/y", slug: "r"}

    assert Translate.accepts?(:video, :gm_gen, gem)
    assert Translate.accepts?(:audio, :gm_gen, gem)
    refute Translate.accepts?(:video, :gm_gen, Map.put(gem, :capabilities, ["vision", "audio"]))
    assert Translate.accepts?(:audio, :gm_gen, Map.put(gem, :capabilities, ["audio"]))
    refute Translate.accepts?(:video, :oa_chat, gpt)
    assert Translate.accepts?(:video, :oa_chat, %{gpt | upstream_model: "qwen2.5-vl"})
    assert Translate.accepts?(:video, :oa_chat, orr)

    refute Translate.accepts?(:video, :an_msg, %{
             api_type: :anthropic,
             upstream_model: "c",
             slug: "a"
           })

    refute Translate.accepts?(:audio, :oa_resp, gpt)
    assert Translate.accepts?(:file, :oa_chat, gpt)
    refute Translate.accepts?(:file, :oa_chat, Map.put(gpt, :capabilities, ["tools"]))
    # OpenRouter parses files for every model
    assert Translate.accepts?(:file, :oa_chat, Map.put(orr, :capabilities, []))
  end

  test "Gemini video parts keep videoMetadata and Files API uris on the way back to Gemini" do
    part = %{
      "fileData" => %{
        "mimeType" => "video/mp4",
        "fileUri" => "https://generativelanguage.googleapis.com/v1beta/files/v1"
      },
      "videoMetadata" => %{"startOffset" => "2s"}
    }

    c = %{"input" => %{"contents" => [%{"role" => "user", "parts" => [%{"text" => "hi"}, part]}]}}
    target = %{api_type: :google, upstream_model: "gemini-2.5-flash", slug: "g"}

    assert {:ok, %{body: %{"contents" => [%{"parts" => [_, ^part]}]}}} =
             Translate.request(req(:gm_gen, c), :gm_gen, target, :strict)
  end

  test "OpenRouter file_data URLs decode as URL documents and stay URLs for OpenRouter" do
    c = %{
      "input" => %{
        "model" => "m",
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "file", "file" => %{"file_data" => "https://ket.example/a.pdf"}}
            ]
          }
        ]
      }
    }

    orr = %{api_type: :openrouter, upstream_model: "x/y", slug: "r"}

    assert {:ok, %{body: %{"messages" => [%{"content" => [%{"file" => %{"file_data" => url}}]}]}}} =
             Translate.request(req(:an_msg, an_doc_url()), :oa_chat, orr, :strict)

    assert url == "https://ket.example/a.pdf"
    assert {:ok, ir, _} = Translate.decode(req(:oa_chat, c))
    assert [%{content: [{:document, %{url: "https://ket.example/a.pdf"}, nil}]}] = ir.messages
  end

  defp an_doc_url,
    do: %{
      "input" => %{
        "model" => "m",
        "max_tokens" => 10,
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "document",
                "source" => %{"type" => "url", "url" => "https://ket.example/a.pdf"}
              }
            ]
          }
        ]
      }
    }

  test "inlining: more than 16 document URLs to fetch fails before any fetch" do
    docs =
      for i <- 1..17,
          do: %{
            "type" => "document",
            "source" => %{"type" => "url", "url" => "https://ket.example/#{i}.pdf"}
          }

    body = put_in(an_doc_url(), ["input", "messages"], [%{"role" => "user", "content" => docs}])
    gm = %{api_type: :google, upstream_model: "gemini-3-flash", slug: "g"}

    assert {:error, %{code: :invalid_input}} =
             Translate.request(req(:an_msg, body), :gm_gen, gm, :lenient)
  end

  test "video URLs to OpenAI Chat must be http(s) or data URLs" do
    body = %{
      "model" => "m",
      "contents" => [
        %{
          "role" => "user",
          "parts" => [
            %{"fileData" => %{"mimeType" => "video/mp4", "fileUri" => "file:///etc/passwd"}}
          ]
        }
      ]
    }

    orr = %{api_type: :openrouter, upstream_model: "google/gemini-2.5-flash", slug: "r"}

    assert {:error, %{code: :invalid_input}} =
             Translate.request(req(:gm_gen, %{"input" => body}), :oa_chat, orr, :strict)
  end

  test "docs/reference/ai-parameters.md is up to date (run `mix ket.gen.ai_params`)" do
    {path, text} = AiParams.output()
    assert File.read!(path) == text, "#{path} is stale: run `mix ket.gen.ai_params`"
  end

  # --- review D #74 regressions -----------------------------------------------------------------------------------

  defp chat_req(body),
    do: %{format: :oa_chat, model: "m", stream: false, body: Map.put(body, "model", "m")}

  test "media inlining is capped per request before any fetch" do
    images =
      for i <- 1..17,
          do: %{"type" => "image_url", "image_url" => %{"url" => "https://x.test/#{i}.png"}}

    body = %{"messages" => [%{"role" => "user", "content" => images}]}

    assert {:error, %{code: :invalid_input, message: msg}} =
             Translate.request(
               chat_req(body),
               :gm_gen,
               target(:google, "gemini-3-flash"),
               :strict
             )

    assert msg =~ "at most 16"
  end

  test "an untranslatable provider response is an upstream error" do
    raw =
      ~s({"candidates":[{"content":{"role":"model","parts":[{"executableCode":{"code":"1"}}]},"finishReason":"STOP"}]})

    assert {:error, %{code: :upstream_error}} = Translate.response(:gm_gen, :oa_chat, raw)
  end

  test "a stream cut before its stop reason ends with the error event and failed" do
    bin =
      ~s(event: message_start
data: {"type":"message_start","message":{"id":"m","model":"c"}}

) <>
        ~s(event: content_block_delta
data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hi"}}

)

    {_, s} = TStream.feed(TStream.new(:an_msg, :oa_chat, "air_test"), bin)
    {out, s} = TStream.finish(s)
    assert s.failed
    assert IO.iodata_to_binary(out) =~ "ended the stream early"
  end

  test "a codec failure mid-stream ends the client stream with the error event" do
    bin = ~s(data: {"choices":[{"delta":{"content":"hi"}}],"usage":{"cost":1}}

)
    s = TStream.new(:oa_chat, :an_msg, "air_test")
    # a decoder that raises stands in for any odd upstream shape
    s = %{s | dec_mod: Ket.AI.TranslateTest.Boom}
    {out, s} = TStream.feed(s, bin)
    assert s.failed and s.ended
    assert IO.iodata_to_binary(out) =~ "cannot be translated"
  end

  test "a Gemini stream blocked by promptFeedback stops with content_filter" do
    bin = ~s(data: {"promptFeedback":{"blockReason":"SAFETY"}}

)
    {out, s} = TStream.feed(TStream.new(:gm_gen, :an_msg, "air_test"), bin)
    {tail, s} = TStream.finish(s)
    refute s.failed
    assert IO.iodata_to_binary([out, tail]) =~ ~s("stop_reason":"refusal")
  end

  test "decoders keep order with reversed accumulators (system prefix, tool calls, consecutive items)" do
    body = %{
      "messages" => [
        %{"role" => "system", "content" => "a"},
        %{"role" => "developer", "content" => "b"},
        %{"role" => "user", "content" => "q"},
        %{
          "role" => "assistant",
          "tool_calls" =>
            for(
              n <- ["f1", "f2", "f3"],
              do: %{
                "id" => n,
                "type" => "function",
                "function" => %{"name" => n, "arguments" => "{}"}
              }
            )
        }
      ]
    }

    {:ok, %{body: up}} =
      Translate.request(
        chat_req(body),
        :an_msg,
        target(:anthropic, "claude-sonnet-5-5"),
        :lenient
      )

    assert [%{"text" => "a"}, %{"text" => "b"}] = up["system"]
    [_, %{"content" => calls}] = up["messages"]
    assert for(%{"id" => id} <- calls, do: id) == ["f1", "f2", "f3"]

    resp = %{
      format: :oa_resp,
      model: "m",
      stream: false,
      body: %{
        "model" => "m",
        "instructions" => "i",
        "input" => [
          %{"role" => "system", "content" => "s"},
          %{"role" => "user", "content" => "q"},
          %{
            "type" => "message",
            "role" => "assistant",
            "content" => [%{"type" => "output_text", "text" => "t"}]
          },
          %{"type" => "function_call", "call_id" => "c1", "name" => "f", "arguments" => "{}"},
          %{"type" => "function_call", "call_id" => "c2", "name" => "f", "arguments" => "{}"},
          %{"type" => "function_call_output", "call_id" => "c1", "output" => "r1"},
          %{"type" => "function_call_output", "call_id" => "c2", "output" => "r2"}
        ]
      }
    }

    {:ok, %{ir: ir}} =
      Translate.request(resp, :an_msg, target(:anthropic, "claude-sonnet-5-5"), :lenient)

    assert [{:text, "i", _}, {:text, "s", _}] = ir.system
    [_, %{role: :assistant, content: a}, %{role: :tool, content: t}] = ir.messages
    assert [{:text, "t", _}, {:tool_use, "c1", _, _}, {:tool_use, "c2", _, _}] = a
    assert [{:tool_result, "c1", _, _, _}, {:tool_result, "c2", _, _, _}] = t
  end

  test "Gemini history without ids matches responses to the oldest unanswered call of the name" do
    fc = %{"functionCall" => %{"name" => "f", "args" => %{}}}
    fr = fn id -> %{"functionResponse" => Map.merge(%{"name" => "f", "response" => %{}}, id)} end

    req = %{
      format: :gm_gen,
      model: "gem/gemini",
      stream: false,
      body: nil,
      raw:
        IR.json(%{
          "contents" => [
            %{"role" => "user", "parts" => [%{"text" => "q"}]},
            %{"role" => "model", "parts" => [fc, fc, fc]},
            %{"role" => "user", "parts" => [fr.(%{"id" => "call_1_0"}), fr.(%{}), fr.(%{})]}
          ]
        })
    }

    {:ok, %{ir: ir}} =
      Translate.request(req, :an_msg, target(:anthropic, "claude-sonnet-5-5"), :lenient)

    results = for %{content: c} <- ir.messages, {:tool_result, id, _, _, _} <- c, do: id
    assert results == ["call_1_0", "call_1_1", "call_1_2"]
  end
end

defmodule Ket.AI.TranslateTest.Boom do
  @moduledoc false
  def decode_event(_name, _data, _st), do: raise(ArgumentError, "odd shape")
end

defmodule Ket.Flags.VectorsTest do
  # The flag-vectors conformance suite (05 §3.8); every SDK runs the same files.
  # `KET_UPDATE_VECTORS=1 mix test test/ket/flags/vectors_test.exs` rewrites the `kir` (and `payload.regex`) of every
  # case that has a `source` from the current compiler; review the diff before committing.
  use ExUnit.Case, async: true

  alias Ket.Flags.Eval, as: FlagEval
  alias Ket.Flags.{Expr, Hash, KIR}
  alias Ket.Flags.KIR.Eval

  @dir Path.expand("../../../../packages/flag-vectors", __DIR__)
  @kex Path.join(@dir, "kex.json")

  defp read(file), do: file |> File.read!() |> Jason.decode!()

  test "hash.json: murmur3 and bucket" do
    v = read(Path.join(@dir, "hash.json"))

    for %{"input" => input, "h" => h} <- v["murmur3"], do: assert(Hash.murmur3(input) == h, input)

    for c <- v["bucket"] do
      assert Hash.murmur3(c["input"]) == c["h"], c["input"]
      assert Hash.bucket(c["salt"], c["purpose"], c["unit"]) == c["bucket"], c["input"]
    end
  end

  describe "kex.json" do
    setup do
      if System.get_env("KET_UPDATE_VECTORS") == "1", do: update!()
      %{v: read(@kex)}
    end

    test "cases: compile to the stored KIR, evaluate to the expected result", %{v: v} do
      for c <- v["cases"], do: run_case(v, c, :local)
    end

    test "serverCases (Ket only, never sent to SDKs)", %{v: v} do
      for c <- v["serverCases"], do: run_case(v, c, :server)
    end

    test "rejects: KIR the loader refuses, even where never evaluated", %{v: v} do
      for c <- v["rejects"] do
        assert {:error, msg} = KIR.load(c["kir"], c["payload"] || %{}), c["name"]
        assert is_binary(msg)
      end
    end

    test "compileErrors: position and message", %{v: v} do
      bad =
        for %{"source" => src} = c <- v["compileErrors"],
            res = Expr.compile(src),
            not error_matches?(res, c),
            do: {String.slice(src, 0, 60), res}

      assert bad == []
    end
  end

  describe "flags.json" do
    setup do
      %{v: read(Path.join(@dir, "flags.json"))}
    end

    test "cases (SDK payload)", %{v: v} do
      assert length(v["cases"]) > 50
      for c <- v["cases"], do: run_flag_case(v, c, v["contexts"])
    end

    test "serverCases (server payload: overrides, srv rules, usr unit, policy rules)", %{v: v} do
      for c <- v["serverCases"], do: run_flag_case(v, c, v["serverContexts"])
    end

    test "evaluate_all agrees with evaluate", %{v: v} do
      loaded = FlagEval.load(v["payloads"]["sdk"])

      for {_, ctx} <- v["contexts"],
          {k, r} <- FlagEval.evaluate_all(loaded, ctx, now: v["now"]) do
        assert r == FlagEval.evaluate(loaded, k, ctx, now: v["now"]), k
      end
    end
  end

  @always ~w(value variant reason reasonDetail ruleId errorCode experimentId policyModel)
  @field %{
    "value" => :value,
    "variant" => :variant,
    "reason" => :reason,
    "reasonDetail" => :reason_detail,
    "ruleId" => :rule_id,
    "errorCode" => :error_code,
    "experimentId" => :experiment_id,
    "policyModel" => :policy_model,
    "flagVersion" => :flag_version,
    "flagId" => :flag_id,
    "unit" => :unit,
    "track" => :track
  }

  defp run_flag_case(v, c, contexts) do
    opts = [now: v["now"], type: c["type"]]
    opts = if Map.has_key?(c, "default"), do: [{:default, c["default"]} | opts], else: opts
    r = FlagEval.evaluate(v["payloads"][c["payload"]], c["flag"], contexts[c["context"]], opts)

    # === keeps integers integers (an integer flag must not come back as 3.0)
    for k <- Enum.uniq(@always ++ Map.keys(c["expect"])) do
      assert Map.fetch!(r, @field[k]) === c["expect"][k], "#{c["name"]}: #{k} in #{inspect(r)}"
    end
  end

  defp error_matches?({:error, e}, c),
    do: e.line == c["line"] and e.col == c["col"] and String.contains?(e.message, c["message"])

  defp error_matches?(_, _), do: false

  defp run_case(v, c, locality) do
    name = c["name"]
    payload = c["payload"] || %{}

    if src = c["source"] do
      assert {:ok, out} = Expr.compile(src), "#{name}: #{inspect(Expr.compile(src))}"
      assert out.kir == c["kir"], "#{name}: compiled #{Jason.encode!(out.kir)}"
      assert out.regex == (payload["regex"] || %{}), name
      assert out.locality == locality, name
    end

    ctx = Map.fetch!(v["contexts"], c["context"])

    got =
      with {:ok, node} <- KIR.load(c["kir"], payload),
           {:ok, b} <- Eval.eval_condition(node, ctx, now: v["now"], unit: c["unit"]),
           do: b,
           else: (_ -> "error")

    assert got == c["expect"], "#{name}: got #{inspect(got)}"
  end

  # rewrites kir/payload.regex from the compiler, keeping key order and the one-case-per-line layout
  defp update! do
    doc = @kex |> File.read!() |> Jason.decode!(objects: :ordered_objects)

    values =
      for {k, v} <- doc.values do
        if k in ["cases", "serverCases"], do: {k, Enum.map(v, &compiled/1)}, else: {k, v}
      end

    File.write!(@kex, pretty(%{doc | values: values}))
  end

  defp compiled(%Jason.OrderedObject{} = c) do
    case c["source"] do
      nil ->
        c

      src ->
        {:ok, out} = Expr.compile(src)
        c = put(c, "kir", out.kir)
        payload = c["payload"] || %Jason.OrderedObject{values: []}

        payload =
          if out.regex == %{},
            do: delete(payload, "regex"),
            else: put(payload, "regex", out.regex)

        if payload.values == [],
          do: delete(c, "payload"),
          else: put(c, "payload", payload, "kir")
    end
  end

  defp put(%Jason.OrderedObject{values: vs} = o, k, v, after_key \\ nil) do
    cond do
      List.keymember?(vs, k, 0) -> %{o | values: List.keyreplace(vs, k, 0, {k, v})}
      after_key -> %{o | values: insert_after(vs, after_key, {k, v})}
      true -> %{o | values: vs ++ [{k, v}]}
    end
  end

  defp insert_after(vs, key, kv) do
    i = Enum.find_index(vs, &(elem(&1, 0) == key))
    List.insert_at(vs, i + 1, kv)
  end

  defp delete(%Jason.OrderedObject{values: vs} = o, k),
    do: %{o | values: List.keydelete(vs, k, 0)}

  defp pretty(%Jason.OrderedObject{values: vs}),
    do:
      "{\n" <>
        Enum.map_join(vs, ",\n", fn {k, v} -> "  #{Jason.encode!(k)}: #{level1(v)}" end) <>
        "\n}\n"

  defp level1(%Jason.OrderedObject{values: [_ | _] = vs}),
    do:
      "{\n" <>
        Enum.map_join(vs, ",\n", fn {k, v} -> "    #{Jason.encode!(k)}: #{Jason.encode!(v)}" end) <>
        "\n  }"

  defp level1([_ | _] = l),
    do: "[\n" <> Enum.map_join(l, ",\n", &("    " <> Jason.encode!(&1))) <> "\n  ]"

  defp level1(v), do: Jason.encode!(v)
end

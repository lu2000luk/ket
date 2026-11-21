defmodule KetSdk.FlagsVectorsTest do
  # packages/flag-vectors (05 §3.8), the SDK cases; serverCases and compileErrors are server-only.
  use ExUnit.Case, async: true

  alias KetSdk.Flags.{Eval, Hash, KIR}
  alias KetSdk.Flags.KIR.Eval, as: KEval
  alias KetSdk.TestJSON

  @dir Path.expand("../../flag-vectors", __DIR__)

  defp read(file), do: @dir |> Path.join(file) |> File.read!() |> TestJSON.plain()

  test "hash.json: murmur3 and bucket" do
    v = read("hash.json")
    for %{"input" => input, "h" => h} <- v["murmur3"], do: assert(Hash.murmur3(input) == h, input)

    for c <- v["bucket"] do
      assert Hash.murmur3(c["input"]) == c["h"], c["input"]
      assert Hash.bucket(c["salt"], c["purpose"], c["unit"]) == c["bucket"], c["input"]
    end
  end

  test "kex.json cases: KIR + context evaluate to the expected result" do
    v = read("kex.json")
    assert length(v["cases"]) > 50

    for c <- v["cases"] do
      ctx = Map.fetch!(v["contexts"], c["context"])

      got =
        with {:ok, node} <- KIR.load(c["kir"], c["payload"] || %{}),
             {:ok, b} <- KEval.eval_condition(node, ctx, now: v["now"], unit: c["unit"]),
             do: b,
             else: (_ -> "error")

      assert got == c["expect"], "#{c["name"]}: got #{inspect(got)}"
    end
  end

  test "kex.json rejects: KIR the loader refuses" do
    for c <- read("kex.json")["rejects"] do
      assert {:error, msg} = KIR.load(c["kir"], c["payload"] || %{}), c["name"]
      assert is_binary(msg)
    end
  end

  @always ~w(value variant reason reasonDetail ruleId errorCode experimentId)
  @field %{
    "value" => :value,
    "variant" => :variant,
    "reason" => :reason,
    "reasonDetail" => :reason_detail,
    "ruleId" => :rule_id,
    "errorCode" => :error_code,
    "experimentId" => :experiment_id,
    "flagVersion" => :flag_version,
    "flagId" => :flag_id,
    "unit" => :unit,
    "track" => :track
  }

  test "flags.json cases (SDK payload)" do
    v = read("flags.json")
    assert length(v["cases"]) > 50
    loaded = Eval.load(v["payloads"]["sdk"])

    for c <- v["cases"] do
      opts = [now: v["now"], type: c["type"]]
      opts = if Map.has_key?(c, "default"), do: [{:default, c["default"]} | opts], else: opts
      r = Eval.evaluate(loaded, c["flag"], v["contexts"][c["context"]], opts)

      # === keeps integers integers
      for k <- Enum.uniq(@always ++ Map.keys(c["expect"])) do
        assert Map.fetch!(r, @field[k]) === c["expect"][k], "#{c["name"]}: #{k} in #{inspect(r)}"
      end
    end
  end
end

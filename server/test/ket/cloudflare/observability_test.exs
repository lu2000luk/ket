defmodule Ket.Cloudflare.ObservabilityTest do
  # #581 (28 §3.4, §8.4): the observability block of a worker, pure
  use ExUnit.Case, async: true

  alias Ket.Cloudflare.Observability, as: O

  @ket %{"traces" => ["ket-traces"], "logs" => ["ket-logs"]}
  @theirs %{
    "enabled" => true,
    "redact_query_string" => true,
    "traces" => %{
      "enabled" => true,
      "destinations" => ["honeycomb"],
      "head_sampling_rate" => 0.1,
      "propagation_policy" => nil
    },
    "logs" => %{"enabled" => false, "invocation_logs" => false}
  }

  test "`enabled` alone means logs only" do
    n = O.normal(%{"enabled" => true, "head_sampling_rate" => 0.5})
    assert %{"enabled" => true, "head_sampling_rate" => 0.5, "persist" => true} = n["logs"]
    assert n["traces"]["enabled"] == false
    assert %{"enabled" => false} = O.normal(nil)
  end

  test "enable keeps other destinations and settings; disable restores them" do
    new = O.enable(@theirs, @ket, %{})
    assert new["redact_query_string"] == true

    assert %{"destinations" => ["honeycomb", "ket-traces"], "head_sampling_rate" => 0.1} =
             new["traces"]

    # a signal that was on keeps what Cloudflare stores; one that was off is stored nowhere but here
    assert new["traces"]["persist"] == true
    refute Map.has_key?(new["traces"], "propagation_policy")

    assert %{"enabled" => true, "destinations" => ["ket-logs"], "persist" => false} = new["logs"]
    assert new["logs"]["invocation_logs"] == false
    assert O.exports?(new, "traces", ["ket-traces"])
    # the same again changes nothing
    assert O.enable(new, @ket, %{}) == new

    opts = %{
      head_sampling_rate: 0,
      persist: true,
      invocation_logs: true,
      propagation_policy: "accept"
    }

    all = O.enable(@theirs, @ket, opts)
    assert %{"head_sampling_rate" => 0, "propagation_policy" => "accept"} = all["traces"]
    assert %{"persist" => true, "invocation_logs" => true} = all["logs"]

    before = O.normal(@theirs)
    assert O.disable(new, @ket, before, {new, ["traces", "logs"]}) == before
  end

  test "disable leaves what was changed since, and turns off what goes nowhere" do
    new = O.enable(@theirs, @ket, %{})
    changed = put_in(new["traces"]["head_sampling_rate"], 0.9)
    off = O.disable(changed, @ket, O.normal(@theirs), {new, ["traces", "logs"]})

    assert %{"destinations" => ["honeycomb"], "head_sampling_rate" => 0.9, "enabled" => true} =
             off["traces"]

    # a worker Ket did not turn on
    only = O.enable(nil, @ket, %{})
    assert %{"enabled" => false} = off = O.disable(only, @ket, nil, {nil, []})
    assert off["traces"]["enabled"] == false and off["logs"]["enabled"] == false

    # one of two destinations leaves
    two = O.enable(only, %{"traces" => ["ket-b"]}, %{})
    left = O.disable(two, %{"traces" => ["ket-b"]}, O.normal(nil), {two, []})
    assert left["traces"]["destinations"] == ["ket-traces"] and left["enabled"]
  end

  test "after a deploy: undo follows the new config, and the export comes back as it was written" do
    written = O.enable(@theirs, @ket, %{head_sampling_rate: 0.2})
    deployed = %{"enabled" => true, "traces" => %{"enabled" => true, "destinations" => ["axiom"]}}
    before = O.rebase(O.normal(@theirs), deployed, @ket)
    assert before["traces"]["destinations"] == ["axiom"]

    back = O.again(deployed, @ket, written)
    assert back["traces"]["destinations"] == ["axiom", "ket-traces"]
    assert back["traces"]["head_sampling_rate"] == 0.2
    assert O.again(back, @ket, written) == back

    # nothing lost: undo stays what it was
    assert O.rebase(O.normal(@theirs), written, @ket) == O.normal(@theirs)
  end

  test "Wrangler config and its diff" do
    on = O.enable(nil, %{"traces" => ["ket-traces"]}, %{})

    assert O.toml(on) == """
           [observability]
           enabled = true

           [observability.traces]
           enabled = true
           destinations = ["ket-traces"]
           head_sampling_rate = 1
           persist = false

           [observability.logs]
           enabled = false
           invocation_logs = true
           """

    assert %{"observability" => %{"enabled" => true, "logs" => %{"enabled" => false}}} =
             Jason.decode!(O.jsonc(on))

    assert O.toml(O.normal(nil)) == ""
    assert Jason.decode!(O.jsonc(O.normal(nil))) == %{}
    assert O.diff("a\nb\n", "a\nc\n") == "  a\n- b\n+ c\n"
    assert O.diff("a\n", "a\n") == ""
    assert O.diff("", O.toml(on)) =~ "+ destinations = [\"ket-traces\"]\n"
  end
end

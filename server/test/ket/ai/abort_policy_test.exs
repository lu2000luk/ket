defmodule Ket.AI.AbortPolicyTest do
  # 04 §3.6 / OD-61: the stored policy forms, the KEX `when` form on the custom variable schema, resolution order
  use ExUnit.Case, async: true

  alias Ket.AI.AbortPolicy
  alias Ket.Flags.Expr
  alias KetWeb.AI.Proxy

  @vars %{
    "request" => %{"model" => "oai/gpt", "properties" => %{"resumable" => "1"}, "stream" => true},
    "stream" => %{"elapsed_ms" => 1200, "output_tokens_est" => 2500}
  }

  test "parse accepts cancel, drain and a compiling local when expression" do
    assert {:ok, :cancel} = AbortPolicy.parse("cancel")
    assert {:ok, :drain} = AbortPolicy.parse(:drain)

    assert {:ok, %{when: "stream.elapsed_ms > 5"}} =
             AbortPolicy.parse(%{"when" => "stream.elapsed_ms > 5"})

    assert {:error, %{code: :invalid_input}} = AbortPolicy.parse("stop")
    assert {:error, %{code: :invalid_input}} = AbortPolicy.parse(%{when: "true", other: 1})

    assert {:error, %{code: :invalid_input}} =
             AbortPolicy.parse(%{"when" => "true", "other" => 1})

    # unknown variables name the schema, a non-bool is rejected, server lookups are refused
    assert {:error, %{details: %{errors: [%{message: msg}]}}} =
             AbortPolicy.parse(%{when: "user.id == \"u\""})

    assert msg =~ "unknown variable user.id"
    assert {:error, _} = AbortPolicy.parse(%{when: "stream.elapsed_ms + 1"})
    assert {:error, %{message: m}} = AbortPolicy.parse(%{when: "inCohort(\"c\")"})
    assert m =~ "local"
  end

  test "a when policy decides drain or cancel at abort time from the variables" do
    p =
      AbortPolicy.compile(%{
        when: ~s(stream.output_tokens_est > 2000 || request.properties.resumable == "1")
      })

    assert {:when, _} = p
    assert AbortPolicy.decide(nil, p, fn -> @vars end) == :drain

    short = %{
      @vars
      | "stream" => %{"elapsed_ms" => 10, "output_tokens_est" => 3},
        "request" => %{}
    }

    assert AbortPolicy.decide(nil, p, fn -> short end) == :cancel

    # an evaluation error cancels (a string compared as a number)
    bad = AbortPolicy.compile(%{when: "request.properties.n > 2"})
    vars = %{"request" => %{"properties" => %{"n" => "x"}}}
    assert AbortPolicy.decide(nil, bad, fn -> vars end) == :cancel
  end

  test "the request value wins over the model's policy, else cancel; vars are built only for when" do
    no_vars = fn -> flunk("vars built") end
    assert AbortPolicy.decide(:cancel, :drain, no_vars) == :cancel
    assert AbortPolicy.decide(:drain, {:when, true}, no_vars) == :drain
    assert AbortPolicy.decide(nil, :drain, no_vars) == :drain
    assert AbortPolicy.decide(nil, nil, no_vars) == :cancel

    assert AbortPolicy.effect(%{"t" => "ai.set_abort_behavior", "v" => "drain"}) == :drain
    assert AbortPolicy.effect("cancel") == :cancel
    assert AbortPolicy.effect("later") == nil
    assert AbortPolicy.effect(nil) == nil
  end

  test "the text column round-trips every form; a broken stored source compiles to cancel" do
    for p <- [:cancel, :drain, %{when: "stream.elapsed_ms > 100"}] do
      {:ok, db} = AbortPolicy.dump(p)
      assert {:ok, ^p} = AbortPolicy.load(db)
    end

    assert AbortPolicy.load("{\"x\":1}") == :error

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert AbortPolicy.compile(%{when: "nope.x"}) == :cancel
      end)

    assert log =~ "on_client_abort.when no longer compiles"
    assert AbortPolicy.view(:drain) == "drain"
    assert AbortPolicy.view(%{when: "true"}) == %{when: "true"}
  end

  test "Ket.Flags.Expr :vars: exact keys and .* prefixes, nothing else" do
    vars = %{"a.b" => :number, "p.*" => :dyn}

    assert {:ok, %{locality: :local}} =
             Expr.compile("a.b > 1 && p.x.y == 2", vars: vars)

    assert {:error, %{hint: hint}} = Expr.compile("user.props.x == 1", vars: vars)
    assert hint =~ "a.b, p.*"
    assert {:error, _} = Expr.compile("p == 1", vars: vars)
  end

  test "the proxy hides request.properties from vk (end-user) callers" do
    ctx = fn kind ->
      %{
        req: %{
          body: %{"metadata" => %{"resumable" => "1"}},
          model: "m",
          format: :openai,
          stream: true,
          est_input_tokens: 1
        },
        attempt: %{client_headers: [{"ket-properties", ~s({"resumable":"1"})}]},
        target: %{provider: %{slug: "oai", api_type: :openai}, upstream_model: "m"},
        auth: %{key_id: "k", kind: kind},
        t0: System.monotonic_time(:microsecond)
      }
    end

    acc = %{scan: %{out_bytes: 0}}
    p = AbortPolicy.compile(%{when: ~s(request.properties.resumable == "1")})

    for {kind, want} <- [sk: :drain, vk: :cancel] do
      vars = Proxy.abort_vars(acc, ctx.(kind))
      assert AbortPolicy.decide(nil, p, fn -> vars end) == want
    end
  end
end

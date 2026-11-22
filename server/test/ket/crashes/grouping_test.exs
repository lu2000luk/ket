defmodule Ket.Crashes.GroupingTest do
  # grouping_version 1 is frozen: the fingerprints of the recorded Sentry SDK events (test/fixtures/sentry) and
  # the hand-built events (test/fixtures/grouping/events.json) are pinned in test/fixtures/grouping/expected.json.
  # A change that moves one ships as grouping_version 2. GROUPING_FIXTURES_WRITE=1 rewrites the file (review the diff).
  use ExUnit.Case, async: true

  alias Ket.Crashes.{Envelope, Grouping, Normalize}
  alias Ket.Crashes.Grouping.Rules

  @dir Path.expand("../../fixtures/grouping", __DIR__)
  @sentry Path.expand("../../fixtures/sentry", __DIR__)
  @recorded ~w(android-exception browser-exception cocoa-exception dotnet-exception go-exception go-message
               node-exception node-large node-message python-exception python-message)

  defp events do
    built = @dir |> Path.join("events.json") |> File.read!() |> Jason.decode!()
    Map.merge(built, Map.new(@recorded, &{"sentry/" <> &1, sentry(&1)}))
  end

  defp sentry(name) do
    meta = @sentry |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
    body = File.read!(Path.join(@sentry, name <> ".body"))
    {:ok, r} = Envelope.stream_parse([body], meta["headers"]["content-encoding"])
    %{payload: p} = Enum.find(r.items, &(&1.type == "event"))
    {:ok, e} = Normalize.event(Jason.decode!(p), "event", r.header, 1_763_800_000_000)
    e
  end

  defp hex(event, rules \\ nil),
    do: Base.encode16(Grouping.group(event, rules).fingerprint, case: :lower)

  test "the pinned fingerprints and titles of grouping_version 1" do
    actual =
      Map.new(events(), fn {name, e} ->
        g = Grouping.group(e)
        {name, %{"fingerprint" => hex(e), "title" => g.title, "components" => g.components}}
      end)

    file = Path.join(@dir, "expected.json")

    if System.get_env("GROUPING_FIXTURES_WRITE") == "1",
      do: File.write!(file, Jason.encode_to_iodata!(actual, pretty: true))

    expected = file |> File.read!() |> Jason.decode!()

    for {name, want} <- expected do
      assert actual[name] == want, "#{name} regrouped: #{inspect(actual[name])}"
    end

    assert Map.keys(actual) -- Map.keys(expected) == []
  end

  test "line numbers, columns, build hashes, hosts, query strings and versions do not regroup" do
    e = events()["js_minified"]
    moved = update_frames(e, fn f -> %{f | "lineno" => 9, "colno" => 7} end)

    rebuilt =
      update_frames(e, fn f ->
        Map.update!(
          f,
          "abs_path",
          &String.replace(&1, ["4f9a1c2b", "app.example.com"], "77aa00ff")
        )
      end)

    assert hex(moved) == hex(e)
    assert hex(rebuilt) == hex(e)

    n = events()["node_modules"]

    bumped =
      update_frames(n, fn f ->
        Map.update!(f, "filename", &String.replace(&1, "8.11.3", "8.12.0"))
      end)

    assert hex(bumped) == hex(n)
  end

  test "only in-app frames count when some are in-app; a different function regroups" do
    e = events()["js_minified"]
    lib = update_frames(e, fn f -> if f["in_app"], do: f, else: %{f | "function" => "other"} end)
    assert hex(lib) == hex(e)

    app = update_frames(e, fn f -> if f["in_app"], do: %{f | "function" => "other"}, else: f end)
    refute hex(app) == hex(e)
  end

  test "messages group by their constant parts" do
    e = events()["message_only"]

    other = %{
      e
      | "message" =>
          "user 9 failed at 2027-01-01T00:00:00Z from 192.168.1.1 req 11111111-2222-3333-4444-555555555555 token 0123456789abcdef mail z@y.org said \"another long quoted text\""
    }

    assert hex(other) == hex(e)
    refute hex(%{e | "message" => "something else"}) == hex(e)

    assert Grouping.normalize_message("id 42 at 0xDEADBEEF") == "id <n> at <hex>"
  end

  test "paths and native and JVM names normalize" do
    assert Grouping.normalize_path("https://cdn.x.io/assets/app.3f9c2a1b.js?v=1#x") ==
             "/assets/app<h>.js"

    assert Grouping.normalize_path("/a/node_modules/@scope/pkg@1.2.3/x.js") ==
             "/a/node_modules/@scope/pkg/x.js"

    [native] =
      Grouping.default_components(events()["native_templates"]) --
        ["type:EXC_BAD_ACCESS", "pkg:libc.so.6"]

    assert native == "acme::Cart::apply"

    assert Enum.any?(
             Grouping.default_components(events()["java_lambda"]),
             &(&1 == "com.acme.Cart|lambda$apply")
           )
  end

  test "an SDK fingerprint expands {{ default }}; a server rule wins over it" do
    e = events()["sdk_fingerprint"]
    plain = Map.delete(e, "fingerprint")
    refute hex(e) == hex(plain)
    assert Grouping.group(e).components == Grouping.default_components(plain) ++ ["checkout"]

    rules =
      Rules.compile(%{
        "fingerprint_rules" => [
          %{"match" => %{"value_regex" => "^bo+m$"}, "fingerprint" => ["{{ type }}", "all-booms"]}
        ]
      })

    assert Grouping.group(e, rules).components == ["Error", "all-booms"]

    tagged =
      Rules.compile(%{
        "fingerprint_rules" => [%{"match" => %{"tag" => "k=v"}, "fingerprint" => ["t"]}]
      })

    assert Grouping.group(e, tagged).components == Grouping.group(e).components
    assert Grouping.group(Map.put(e, "tags", %{"k" => "v"}), tagged).components == ["t"]
  end

  test "stack rules mark frames in-app, library or out of grouping" do
    e = events()["js_minified"]

    in_app =
      Rules.compile(%{
        "stack_rules" => [%{"match" => %{"path_glob" => "**/vendor-*"}, "action" => "+app"}]
      })

    g = Grouping.group(e, in_app)
    assert Enum.all?(hd(g.event["exception"])["stacktrace"]["frames"], & &1["in_app"])
    refute hex(e, in_app) == hex(e)

    drop =
      Rules.compile(%{
        "stack_rules" => [%{"match" => %{"function_glob" => "apply*"}, "action" => "-group"}]
      })

    # no in-app frame left: every remaining frame counts
    assert Grouping.group(e, drop).components == ["type:TypeError", "/assets/vendor<h>.js|r"]
  end

  test "rule validation" do
    assert {:ok, [_]} =
             Rules.validate(:stack, [%{"match" => %{"package" => "libc*"}, "action" => "-group"}])

    assert {:error, %{code: :invalid_input}} =
             Rules.validate(:stack, [%{"match" => %{"bad" => "x"}, "action" => "+app"}])

    assert {:error, _} =
             Rules.validate(:fingerprint, [
               %{"match" => %{"value_regex" => "("}, "fingerprint" => ["x"]}
             ])

    assert {:error, _} =
             Rules.validate(:fingerprint, [%{"match" => %{"type" => "E"}, "fingerprint" => []}])

    assert {:error, _} =
             Rules.validate(:ownership, [%{"match" => %{"type" => "E"}, "assignee" => "bob"}])

    assert {:error, _} = Rules.validate(:stack, Enum.map(1..101, fn _ -> %{} end))
    assert Regex.match?(Rules.glob("src/**/*.ts"), "src/a/b/c.ts")
    refute Regex.match?(Rules.glob("src/*.ts"), "src/a/c.ts")
  end

  test "title and culprit" do
    g = Grouping.group(events()["js_minified"])
    assert g.title == "TypeError: x is undefined"
    assert g.culprit == "applyCoupon (/assets/index<h>.js)"
    assert Grouping.group(%{"exception" => []}).title == "<unlabeled event>"
    refute Grouping.overflow() == Grouping.hash(["overflow"])
  end

  defp update_frames(e, fun) do
    update_in(e, ["exception", Access.all(), "stacktrace", "frames", Access.all()], fun)
  end

  # the grouping v1 regex loop, quadratic on deep nesting: the linear strip must match it exactly
  defp old_strip(s) do
    case String.replace(s, ~r/<[^<>]*>/, "") do
      ^s -> String.trim(s)
      t -> old_strip(t)
    end
  end

  test "template stripping is linear and keeps the v1 output" do
    for s <- [
          "std::vector<std::map<int, Foo<Bar>>>::push_back",
          "a<b<c>d",
          "a>b<c",
          "<a>>x",
          " ops<<1>> <x ",
          "plain",
          ""
        ],
        do: assert(Grouping.strip_templates(s) == old_strip(s), inspect(s))

    deep = String.duplicate("<", 4000) <> String.duplicate(">", 4000)
    assert Grouping.strip_templates("f" <> deep) == "f"
  end
end

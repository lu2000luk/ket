defmodule Ket.Crashes.NormalizeTest do
  use ExUnit.Case, async: true

  alias Ket.Crashes.{Envelope, Normalize}

  @fixtures Path.expand("../../fixtures/sentry", __DIR__)

  defmodule Sink do
    @moduledoc false
    def open(_h), do: {:ok, []}
    def write(h, data), do: {:ok, [h | data]}
    def close(h), do: {:ok, IO.iodata_to_binary(h)}
    def abort(_h), do: :ok
    def delete(_ref), do: :ok
  end

  @now 1_795_291_200_000

  # the event item of a fixture, parsed in small chunks as a socket would deliver it
  defp fixture(name) do
    meta = @fixtures |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()
    body = File.read!(Path.join(@fixtures, name <> ".body"))
    chunks = for <<c::binary-size(97) <- body>>, do: c
    tail = binary_part(body, div(byte_size(body), 97) * 97, rem(byte_size(body), 97))

    {:ok, r} =
      Envelope.stream_parse(chunks ++ [tail], meta["headers"]["content-encoding"], sink: Sink)

    {r, Enum.find(r.items, &(&1.type in ["event", "ket.crash"]))}
  end

  defp normalized(name) do
    {r, %{type: type, payload: payload}} = fixture(name)
    {:ok, e} = Normalize.event(Jason.decode!(payload), type, r.header, received_at(r.header))
    {r, e}
  end

  # the fixture's own send time, so its clock is not "skewed" by the years since the recording
  defp received_at(%{"sent_at" => s}),
    do: s |> DateTime.from_iso8601() |> elem(1) |> DateTime.to_unix(:millisecond)

  describe "real and hand-built SDK envelopes" do
    # {fixture, platform, level, handled, [exception types innermost first], app user, extra item types}
    @cases [
      {"node-exception", "node", "error", true, ["TypeError", "Error"], "u_123", ["attachment"]},
      {"node-large", "node", "error", true, ["Error"], "u_123", []},
      {"node-message", "node", "warning", true, [nil], "u_123", []},
      {"browser-exception", "javascript", "error", true, ["TypeError", "Error"], "u_123", []},
      {"python-exception", "python", "error", true, ["ConnectionError", "RuntimeError"], "u_123",
       []},
      {"python-message", "python", "warning", true, [], "u_123", []},
      {"go-exception", "go", "error", true, ["*errors.errorString", "*fmt.wrapError"], "u_123",
       []},
      {"go-message", "go", "info", true, [], "u_123", []},
      {"dotnet-exception", "other", "error", true,
       ["System.IO.IOException", "System.InvalidOperationException"], "u_123", []},
      {"cocoa-exception", "cocoa", "fatal", false, ["EXC_BAD_ACCESS"], "u_42", ["attachment"]},
      {"android-exception", "java", "error", false, ["IllegalStateException", "RuntimeException"],
       "u_7", ["client_report"]},
      {"android-attachment", "java", "error", true, ["NullPointerException"], "u_7",
       ["attachment", "attachment"]}
    ]

    for {name, platform, level, handled, types, user, others} <- @cases do
      test name do
        {r, e} = normalized(unquote(name))
        assert e["event_id"] == Normalize.event_id(r.header["event_id"])

        assert {e["platform"], e["level"], e["handled"]} ==
                 {unquote(platform), unquote(level), unquote(handled)}

        assert Enum.map(e["exception"], & &1["type"]) == unquote(types)
        assert e["user"] == %{"app_user_id" => unquote(user), "anonymous_id" => nil}
        assert Enum.map(r.items, & &1.type) -- ["event"] == unquote(others)
        assert r.warnings == %{}
        assert is_binary(e["release"]) and e["release"] != ""
        assert e["tags"]["environment"] in ["staging", "production"]
        # the recording time, to the millisecond
        assert abs(e["timestamp"] - received_at(r.header)) < 5_000
        assert e["sdk"]["name"] =~ "sentry."
        refute Jason.encode!(e) =~ "a@example.com"
        refute Jason.encode!(e) =~ "10.0.0.1"

        for x <- e["exception"], x["stacktrace"], f <- x["stacktrace"]["frames"] do
          assert Map.keys(f) --
                   ~w(abs_path filename function module package lineno colno in_app pre_context
                                    post_context context_line instruction_addr image_addr symbol_addr platform
                                    raw_function symbol debug_id addr_mode) == []
        end
      end
    end

    test "messages, chains, threads and debug images" do
      {_, py} = normalized("python-message")
      assert py["message"] == "hello"

      {_, node} = normalized("node-exception")
      assert [cause, top] = node["exception"]
      assert cause["mechanism"]["type"] == "chained"
      assert top["value"] == "failed to load dashboard"
      assert [_ | _] = top["stacktrace"]["frames"]
      assert node["breadcrumbs"] != []
      assert node["tags"]["feature"] == "checkout"

      {_, cocoa} = normalized("cocoa-exception")

      assert [%{"crashed" => true, "name" => "main"}, %{"stacktrace" => %{"frames" => [_]}}] =
               cocoa["threads"]

      assert [%{"type" => "macho", "arch" => "arm64"} | _] = cocoa["debug_meta"]["images"]

      assert [%{"instruction_addr" => "0x1a0001234"} | _] =
               hd(cocoa["exception"])["stacktrace"]["frames"]

      assert cocoa["contexts"]["os"] == %{
               "name" => "iOS",
               "version" => "18.1",
               "build" => "22B83"
             }

      {_, android} = normalized("android-exception")
      assert [%{"type" => "proguard", "uuid" => _}] = android["debug_meta"]["images"]
      assert android["contexts"]["device"]["model"] == "Pixel 9"
    end

    test "session envelopes carry no crash; their session items are kept (release health)" do
      for {name, type} <- [
            {"node-session", "session"},
            {"node-sessions", "sessions"},
            {"cocoa-session", "session"},
            {"android-session", "session"}
          ] do
        {r, nil} = fixture(name)
        assert r.warnings == %{}
        assert [%{type: ^type}] = r.items
      end
    end
  end

  describe "bounds" do
    defp event(e, opts \\ []) do
      header = Keyword.get(opts, :header, %{})

      {:ok, e} =
        Normalize.event(
          e,
          Keyword.get(opts, :type, "event"),
          header,
          Keyword.get(opts, :now, @now)
        )

      e
    end

    test "exceptions, frames, breadcrumbs and tags are cut" do
      frames =
        for i <- 1..1000,
            do: %{"function" => "f#{i}", "lineno" => i, "vars" => %{"password" => "x"}}

      values = for i <- 1..30, do: %{"type" => "E#{i}", "stacktrace" => %{"frames" => frames}}
      crumbs = for i <- 1..500, do: %{"message" => "c#{i}", "timestamp" => 1}
      tags = for(i <- 1..80, into: %{}, do: {"t#{i}", "v"})

      tags =
        Map.merge(tags, %{String.duplicate("k", 33) => "v", "long" => String.duplicate("é", 200)})

      e = event(%{"exception" => %{"values" => values}, "breadcrumbs" => crumbs, "tags" => tags})

      assert length(e["exception"]) == 10
      assert hd(e["exception"])["type"] == "E21"
      frames = hd(e["exception"])["stacktrace"]["frames"]
      assert length(frames) == 250
      assert hd(frames)["function"] == "f1" and List.last(frames)["function"] == "f1000"
      assert Enum.at(frames, 50)["function"] == "f801"
      refute Map.has_key?(hd(frames), "vars")
      assert length(e["breadcrumbs"]) == 100 and hd(e["breadcrumbs"])["message"] == "c401"
      assert map_size(e["tags"]) == 50
      refute Map.has_key?(e["tags"], String.duplicate("k", 33))
      if v = e["tags"]["long"], do: assert(byte_size(v) <= 200 and String.valid?(v))
    end

    test "strings are cut at a UTF-8 boundary, nested values are bounded" do
      extra = for i <- 1..50, into: %{}, do: {"k#{i}", String.duplicate("x", 1000)}
      e = event(%{"message" => String.duplicate("€", 5000), "extra" => extra})
      assert byte_size(e["message"]) <= 8192 and String.valid?(e["message"])
      assert e["extra"] == %{"_truncated" => true}

      # flags at crash time survive an oversized extra
      e = event(%{"extra" => Map.put(extra, "$active_flags", %{"beta" => true})})
      assert e["extra"] == %{"_truncated" => true, "$active_flags" => %{"beta" => "true"}}

      deep = Enum.reduce(1..50, "leaf", fn _, acc -> %{"d" => acc} end)
      e = event(%{"extra" => deep, "contexts" => %{"app" => deep, "custom" => %{"x" => 1}}})
      refute Jason.encode!(e["extra"]) =~ "leaf"
      assert Map.keys(e["contexts"]) == ["app"]
      assert Normalize.bound(Enum.to_list(1..500), 2) == Enum.to_list(1..100)
      assert Normalize.bound(10 ** 30, 2) == nil
    end

    test "NUL bytes are stripped (Postgres text rejects them; one used to stall the issue writer)" do
      assert Normalize.cut(<<0, "Type", 0, "Error">>, 200) == "TypeError"
      assert Normalize.cut(<<0, 0>>, 1) == ""
      e = event(%{"message" => <<0, "boom">>, "release" => <<"web@1", 0>>})
      assert e["message"] == "boom" and e["release"] == "web@1"
    end

    test "request: no cookies, auth headers or data; query strings kept for the PII scrub; user: only the id" do
      e =
        event(%{
          "request" => %{
            "url" => "https://shop.example/checkout?token=secret#frag",
            "method" => "POST",
            "headers" => %{
              "Cookie" => "s=1",
              "Authorization" => "Bearer x",
              "Forwarded" => "for=1.2.3.4",
              "CF-Connecting-IP" => "1.2.3.4",
              "True-Client-IP" => "1.2.3.4",
              "Referer" => "https://shop.example/reset?token=secret",
              "Accept" => "text/html"
            },
            "cookies" => "s=1",
            "data" => %{"card" => "4111"},
            "query_string" => "token=secret"
          },
          "user" => %{
            "id" => 42,
            "email" => "a@b.c",
            "ip_address" => "1.2.3.4",
            "username" => "bob"
          }
        })

      assert e["request"] == %{
               "method" => "POST",
               "url" => "https://shop.example/checkout?token=secret#frag",
               "query_string" => "token=secret",
               "headers" => %{
                 "Accept" => "text/html",
                 "Referer" => "https://shop.example/reset?token=secret"
               }
             }

      # Sentry SDKs that send the query as pairs or a map
      assert event(%{"request" => %{"query_string" => [["a", "1"], ["b", 2]]}})["request"][
               "query_string"
             ] == "a=1&b=2"

      assert event(%{"request" => %{"query_string" => %{"a" => "x y"}}})["request"][
               "query_string"
             ] ==
               "a=x+y"

      assert e["user"] == %{"app_user_id" => "42", "anonymous_id" => nil}

      k =
        event(%{"user" => %{"app_user_id" => "u", "anonymous_id" => "a", "id" => "x"}},
          type: "ket.crash"
        )

      assert k["user"] == %{"app_user_id" => "u", "anonymous_id" => "a"}
    end

    test "out-of-range breadcrumb timestamps are dropped" do
      crumbs = [%{"ts" => 100_000_000_000_000_000_000}, %{"ts" => -1}, %{"ts" => 1_000}]

      assert [%{"ts" => nil}, %{"ts" => nil}, %{"ts" => 1_000}] =
               event(%{"breadcrumbs" => crumbs}, type: "ket.crash")["breadcrumbs"]
    end

    test "breadcrumb URLs keep their query (scrubbed later by Ket.Compliance.PII)" do
      crumbs = [
        %{"category" => "navigation", "data" => %{"from" => "/reset?token=t", "to" => "/home#x"}},
        %{
          "category" => "fetch",
          "data" => %{"url" => "https://api.example/v1?key=k", "status_code" => 200}
        }
      ]

      assert [%{"data" => nav}, %{"data" => fetch}] =
               event(%{"breadcrumbs" => crumbs})["breadcrumbs"]

      assert nav == %{"from" => "/reset?token=t", "to" => "/home#x"}
      assert fetch == %{"url" => "https://api.example/v1?key=k", "status_code" => 200}
    end

    test "time: Sentry seconds, RFC 3339 and ket.crash ms; skew correction; future and old clamps" do
      assert event(%{"timestamp" => (@now - 1000) / 1000})["timestamp"] == @now - 1000

      assert event(%{"timestamp" => "2026-11-21T10:00:00.5+01:00"}, now: 1_795_255_200_000)[
               "timestamp"
             ] ==
               1_795_255_200_000 - 3_600_000 + 500

      assert event(%{"timestamp" => @now - 5}, type: "ket.crash")["timestamp"] == @now - 5
      assert event(%{})["timestamp"] == @now
      assert event(%{"timestamp" => "garbage"})["timestamp"] == @now

      # the client clock is 10 min behind: sent_at and the timestamp move together
      sent = DateTime.from_unix!(@now - 600_000, :millisecond) |> DateTime.to_iso8601()
      e = event(%{"timestamp" => (@now - 605_000) / 1000}, header: %{"sent_at" => sent})
      assert e["timestamp"] == @now - 5_000

      assert event(%{"timestamp" => (@now + 7_200_000) / 1000})["timestamp"] == @now
      old = event(%{"timestamp" => 1})["timestamp"]
      assert old > @now - 367 * 86_400_000 and old < @now - 364 * 86_400_000
    end

    test "ids, levels, platforms, handled" do
      id = "9ec79c33ec9942ab8353589fcb2e04dc"
      assert event(%{"event_id" => id})["event_id"] == "9ec79c33-ec99-42ab-8353-589fcb2e04dc"

      assert event(%{}, header: %{"event_id" => String.upcase(id)})["event_id"] ==
               "9ec79c33-ec99-42ab-8353-589fcb2e04dc"

      assert <<_::binary-14, "7", _::binary>> = event(%{"event_id" => "nope"})["event_id"]

      assert event(%{"level" => "warn"})["level"] == "warning"
      assert event(%{"level" => "bogus"})["level"] == "error"
      assert event(%{"platform" => "swift"})["platform"] == "cocoa"
      assert event(%{"platform" => "rust"})["platform"] == "other"

      unhandled = %{"exception" => [%{"type" => "E", "mechanism" => %{"handled" => false}}]}
      assert event(unhandled)["handled"] == false
      assert event(Map.put(unhandled, "handled", true), type: "ket.crash")["handled"] == true
      assert Normalize.event([1], "event", %{}, @now) == :error
    end
  end
end

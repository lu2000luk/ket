defmodule Ket.CLI.PromptTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Ket.CLI.Prompt

  @plain [tty: false, color: false]
  @tty [tty: true, color: false]

  defp ask(input, fun) do
    me = self()
    out = capture_io(input, fn -> send(me, {:result, fun.()}) end)
    assert_received {:result, result}
    {result, out}
  end

  describe "without a TTY (piped stdin)" do
    test "text reads a line, falls back to the default, re-asks on a validation error" do
      assert {{:ok, "abc"}, _} = ask("abc\n", fn -> Prompt.text("Name", @plain) end)

      assert {{:ok, "dflt"}, out} =
               ask("\n", fn -> Prompt.text("Name", @plain ++ [default: "dflt"]) end)

      assert out =~ "Name (dflt): "

      validate = fn v -> if v == "ok", do: :ok, else: {:error, "say ok"} end

      {result, err} =
        with_io(:stderr, fn ->
          ask("no\nok\n", fn -> Prompt.text("Word", @plain ++ [validate: validate]) end)
        end)

      assert {{:ok, "ok"}, _} = result
      assert err =~ "✖ say ok"
    end

    test "every prompt answers :eof when stdin has ended" do
      assert {:eof, _} = ask("", fn -> Prompt.text("Name", @plain) end)
      assert {:eof, _} = ask("", fn -> Prompt.password("Pw", @plain) end)
      assert {:eof, _} = ask("", fn -> Prompt.confirm("Go?", @plain) end)
      assert {:eof, _} = ask("", fn -> Prompt.select("Pick", ["a", "b"], @plain) end)
    end

    test "password reads one line and never echoes it" do
      assert {{:ok, "s3cret pw"}, out} =
               ask("s3cret pw\n", fn -> Prompt.password("Pw", @plain) end)

      refute out =~ "s3cret"
    end

    test "select prints numbered choices and takes a number, a label or the default" do
      choices = [{:ch, "clickhouse"}, {:duck, "duckdb"}, {:doris, "doris"}]
      assert {{:ok, :duck}, out} = ask("2\n", fn -> Prompt.select("Backend", choices, @plain) end)
      assert out =~ "  1) clickhouse\n  2) duckdb\n  3) doris\n"

      assert {{:ok, :doris}, _} =
               ask("doris\n", fn -> Prompt.select("Backend", choices, @plain) end)

      assert {{:ok, :duck}, _} =
               ask("\n", fn -> Prompt.select("Backend", choices, @plain ++ [default: :duck]) end)

      assert {{:ok, :ch}, _} = ask("9\n1\n", fn -> Prompt.select("Backend", choices, @plain) end)
    end

    test "confirm takes y/yes/n/no and the default for an empty line" do
      assert {{:ok, true}, out} = ask("y\n", fn -> Prompt.confirm("Go?", @plain) end)
      assert out =~ "Go? (y/N)"
      assert {{:ok, false}, _} = ask("no\n", fn -> Prompt.confirm("Go?", @plain) end)
      assert {{:ok, false}, _} = ask("\n", fn -> Prompt.confirm("Go?", @plain) end)

      assert {{:ok, true}, _} =
               ask("maybe\n\n", fn -> Prompt.confirm("Go?", @plain ++ [default: true]) end)
    end
  end

  describe "with a TTY (key input)" do
    test "select moves with the arrow keys and wraps around" do
      choices = ["clickhouse", "duckdb", "doris"]

      assert {{:ok, "duckdb"}, out} =
               ask("\e[B\r", fn -> Prompt.select("Backend", choices, @tty) end)

      assert out =~ "❯ clickhouse"
      assert out =~ "❯ duckdb"
      assert out =~ "✔ duckdb"

      assert {{:ok, "doris"}, _} =
               ask("\e[A\r", fn -> Prompt.select("Backend", choices, @tty) end)

      assert {{:ok, "clickhouse"}, _} =
               ask("\e[A\e[B\r", fn -> Prompt.select("Backend", choices, @tty) end)
    end

    test "select takes a digit at once, starts at the default and aborts on ctrl-c" do
      choices = ["a", "b", "c"]
      assert {{:ok, "c"}, _} = ask("3", fn -> Prompt.select("Pick", choices, @tty) end)

      assert {{:ok, "b"}, _} =
               ask("\r", fn -> Prompt.select("Pick", choices, @tty ++ [default: "b"]) end)

      assert {{:ok, "a"}, _} = ask("9\r", fn -> Prompt.select("Pick", choices, @tty) end)
      assert {:eof, _} = ask("\x03", fn -> Prompt.select("Pick", choices, @tty) end)
    end

    test "password masks every key and handles backspace" do
      assert {{:ok, "pwd"}, out} = ask("pwx\x7fd\r", fn -> Prompt.password("Pw", @tty) end)
      refute out =~ "pwd"
      assert out =~ "***\b \b*"
    end

    test "keys: false reads lines on a TTY too" do
      assert {{:ok, "b"}, _} =
               ask("2\n", fn -> Prompt.select("Pick", ["a", "b"], @tty ++ [keys: false]) end)
    end
  end

  test "colors only when asked or on a TTY without NO_COLOR" do
    assert Prompt.paint("x", :green, color: false) == "x"
    assert IO.iodata_to_binary(Prompt.paint("x", :green, color: true)) == "\e[32mx\e[0m"
    refute Prompt.color?(tty: false)
    assert capture_io(fn -> Prompt.status(:ok, "fine", color: false) end) == "✔ fine\n"
    assert capture_io(:stderr, fn -> Prompt.status(:error, "bad", color: false) end) == "✖ bad\n"
  end
end

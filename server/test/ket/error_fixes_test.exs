defmodule Ket.ErrorFixesTest do
  use ExUnit.Case, async: true

  alias Ket.Error
  alias Ket.Error.Fixes

  test "every registered code has a meaning, a cause and a fix, and no entry is for an unknown code" do
    for e <- Error.reference() do
      assert is_binary(e.meaning) and e.meaning != "", "#{e.code} has no meaning"
      assert is_binary(e.cause) and e.cause != "", "#{e.code} has no cause (Ket.Error.Fixes)"
      assert is_binary(e.fix.text) and e.fix.text != "", "#{e.code} has no fix (Ket.Error.Fixes)"
    end

    known = MapSet.new(Error.reference(), & &1.code)

    for c <- Enum.map(Fixes.codes(), &to_string/1) ++ Enum.map(Fixes.cases_reference(), & &1.code),
        do: assert(c in known, "#{c} is not a registered code")
  end

  test "a missing permission is named with who can give it" do
    %{cause: cause, fix: fix} =
      Error.explain(Error.new(:forbidden, "not allowed", %{permission: "flags:write"}))

    assert cause =~ "`flags:write`"
    assert fix.text =~ "`flags:write`"
    assert fix.page.path == "/$org/settings/members"
  end

  test "a wait names its length" do
    e = Error.new(:rate_limited, "too many requests", %{retry_after: 30})
    assert Error.explain(e).fix.text == "Wait 30 seconds, then try again."

    assert Error.explain(%{e | details: %{retry_after: 600}}).fix.text ==
             "Wait 10 minutes, then try again."
  end

  test "a sharper case wins over the code's entry, by message or by details.reason" do
    for c <- Fixes.cases_reference() do
      code = String.to_existing_atom(c.code)
      match = hd(c.match)
      assert Error.explain(Error.new(code, "x #{match} y")).cause == c.cause
      assert Error.explain(Error.new(code, "x", %{reason: match})).cause == c.cause
    end
  end

  test "the call site's own fix wins" do
    fix = %{cause: "The disk is full.", text: "Free space.", command: "df -h"}

    assert Error.explain(Error.new(:unavailable, "x", %{fix: fix})) == %{
             cause: "The disk is full.",
             fix: %{text: "Free space.", command: "df -h"}
           }
  end

  test "the text for a terminal has the message, why, the fix and its command" do
    text = Error.to_text(Error.new(:unavailable, "the database does not answer"))
    assert text =~ "the database does not answer"
    assert text =~ ~r/^\s*Why: /m
    assert text =~ ~r/^\s*Fix: /m
  end

  test "the problem body and an SSE error event carry both; details drops what became a field" do
    e = Error.new(:rate_limited, "slow down", %{retry_after: 5, limit: 10})
    body = KetWeb.Problem.body(e)
    assert %{cause: _, fix: %{text: "Wait 5 seconds, then try again."}} = body
    assert body.details == %{limit: 10}

    assert %{code: :rate_limited, message: "slow down", cause: _, fix: _} =
             KetWeb.Problem.event(e)
  end
end

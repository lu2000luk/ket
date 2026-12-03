defmodule Ket.Scripts.RenderTest do
  use ExUnit.Case, async: false

  alias Ket.Scripts.Render

  test "past the node's render slots a caller waits, then gets render_busy (429)" do
    assert {:error, %Ket.Error{code: :render_busy, status: 429}} =
             Render.render(%{source: :insight, result: %{}}, max_concurrency: 0, queue_ms: 30)

    assert Render.running() == 0
  end

  test "the bundle key changes with the bundle and names no environment" do
    assert Render.key() =~ ~r/\Aket-render:[0-9a-f]{12}:-\z/
  end
end

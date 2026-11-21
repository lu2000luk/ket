defmodule Ket.Repo.PageTest do
  use ExUnit.Case, async: true

  alias Ket.Repo.Page

  test "list/4 pages a sorted list by key and ends with next: nil" do
    rows = for k <- ~w(c a e b d), do: %{key: k}

    assert {:ok, {[%{key: "a"}, %{key: "b"}], next}} = Page.list(rows, & &1.key, 2, nil)
    assert {:ok, {[%{key: "c"}, %{key: "d"}], next}} = Page.list(rows, & &1.key, 2, next)
    assert {:ok, {[%{key: "e"}], nil}} = Page.list(rows, & &1.key, 2, next)
    # a row deleted since the cursor was handed out does not shift the page
    assert {:ok, {[%{key: "e"}], nil}} = Page.list(rows -- [%{key: "d"}], & &1.key, 2, next)
  end

  test "limit defaults to 50 and is capped at 200" do
    rows = for i <- 1..300, do: %{key: i}
    assert {:ok, {page, _}} = Page.list(rows, & &1.key, nil, nil)
    assert length(page) == 50
    assert {:ok, {page, _}} = Page.list(rows, & &1.key, 1000, nil)
    assert length(page) == 200
  end

  test "a foreign cursor is invalid_input" do
    assert {:error, %Ket.Error{code: :invalid_input}} = Page.list([], & &1, 2, "not-a-cursor!")
    other = Base.url_encode64(Jason.encode!([1, 2]), padding: false)
    assert {:error, %Ket.Error{code: :invalid_input}} = Page.list([], & &1, 2, other)
  end
end

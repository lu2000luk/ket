defmodule Ket.Backups.Restore.SchemaTest do
  # The schema and version rules of a restore (13 §8.4, #253): same version loads, older migrates forward (empty)
  # or loads expand-only (replace, scoped), a :contract migration in between refuses replace and scoped restores
  # and is accepted for an empty instance restore, newer schemas are refused.
  use ExUnit.Case, async: true

  alias Ket.Backups.Restore.Schema

  @opts [versions: [10, 20, 30, 40], contract: [30], analytics_version: 5]

  defp header(app, an \\ 5), do: %{"schema" => %{"appDb" => to_string(app), "analytics" => an}}

  test "same version: load only (migrate_to into a fresh target)" do
    assert {:ok, %{steps: [%{"step" => "load"}]}} =
             Schema.plan(header(40), "replace", true, 40, @opts)

    assert {:ok, %{steps: [%{"step" => "migrate_to", "version" => 40}, %{"step" => "load"}]}} =
             Schema.plan(header(40), "empty", false, nil, @opts)
  end

  test "older and expand-only: replace loads with the defaults, empty migrates forward" do
    assert {:ok, %{steps: [%{"step" => "load", "expand_only" => [40]}]}} =
             Schema.plan(header(30), "replace", true, 40, @opts)

    assert {:ok, %{steps: steps, app_db: %{between: [40], contract: []}}} =
             Schema.plan(header(30), "empty", false, nil, @opts)

    assert steps == [
             %{"step" => "migrate_to", "version" => 30},
             %{"step" => "load"},
             %{"step" => "migrate_up", "versions" => [40]}
           ]
  end

  test "a :contract migration in between: refused for replace and scoped restores, accepted for empty" do
    for {mode, scoped} <- [{"replace", false}, {"replace", true}, {"empty", true}] do
      assert {:error, %Ket.Error{code: :invalid_input, details: %{contract: [30]}} = e} =
               Schema.plan(header(20), mode, scoped, 40, @opts)

      assert e.message =~ "empty instance"
    end

    assert {:ok, %{steps: steps}} = Schema.plan(header(20), "empty", false, 40, @opts)

    assert steps == [
             %{"step" => "rollback_to", "version" => 20, "versions" => [30, 40]},
             %{"step" => "load"},
             %{"step" => "migrate_up", "versions" => [30, 40]}
           ]

    assert {:ok, %{steps: [_, _, %{"step" => "migrate_up"}]}} =
             Schema.plan(header(20), "empty", false, nil, @opts)
  end

  test "newer schemas and a missing version are refused" do
    assert {:error, %Ket.Error{code: :backup_schema_too_new}} =
             Schema.plan(header(50), "empty", false, nil, @opts)

    assert {:error, %Ket.Error{code: :backup_schema_too_new, message: m}} =
             Schema.plan(header(40, 6), "empty", false, nil, @opts)

    assert m =~ "analytics"

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Schema.plan(%{"schema" => %{}}, "empty", false, nil, @opts)
  end

  test "this Ket's migrations: versions ascending, the contract marker read from the files" do
    versions = Schema.versions()
    assert versions == Enum.sort(versions) and length(versions) > 100
    assert Enum.all?(Schema.contract_versions(), &(&1 in versions))
  end
end

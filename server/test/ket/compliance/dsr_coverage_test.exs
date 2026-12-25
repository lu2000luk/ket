defmodule Ket.Compliance.DSRCoverageTest do
  # 06 §5.6.2: every table holding subject data is covered by a registered DSR store (or exempt with a reason).
  use ExUnit.Case, async: true

  alias Ket.Compliance.DSR.{CH, Registry}

  defp stores, do: Registry.all()

  defp claimed(fun) do
    for m <- stores(),
        Code.ensure_loaded?(m),
        function_exported?(m, fun, 0),
        t <- apply(m, fun, []),
        into: MapSet.new(),
        do: t
  end

  test "every store is loaded, named uniquely and has a mode" do
    for m <- stores() do
      assert Code.ensure_loaded?(m), "#{inspect(m)} is registered but does not exist"
      assert m.mode() in [:immediate, :batched]
    end

    names = Enum.map(stores(), & &1.name())
    assert names == Enum.uniq(names)
  end

  test "every ClickHouse table has a ket:dsr header" do
    assert for({t, :missing} <- CH.headers(), do: t) == []
  end

  test "every ClickHouse table with subject columns is erased by a registered store" do
    claimed = claimed(:tables)
    subject = for {t, {:subject, _}} <- CH.headers(), do: t

    assert Enum.reject(subject, &MapSet.member?(claimed, &1)) == [],
           "tables with subject data but no DSR store (add them to a store or mark them exempt=<reason>)"

    # and a store only claims tables whose subject columns it can match
    for t <- claimed,
        do: assert(match?({:subject, [_ | _]}, CH.headers()[t]), "#{t} has no subject columns")
  end

  # loads every module: slow on a cold, busy machine
  @tag timeout: 300_000
  test "every schema with identifier data classes is erased by a registered store or exempt" do
    {:ok, modules} = :application.get_key(:ket, :modules)
    claimed = claimed(:app_tables)

    schemas =
      for m <- modules,
          Code.ensure_loaded?(m),
          function_exported?(m, :__data_classes__, 0),
          Enum.any?(m.__data_classes__(), fn {_, classes} -> :identifier in classes end),
          do: m

    assert schemas != []

    uncovered =
      for m <- schemas,
          not function_exported?(m, :__dsr_exempt__, 0),
          not MapSet.member?(claimed, m.__schema__(:source)),
          do: {m, m.__schema__(:source)}

    assert uncovered == [], "schemas with subject data but no DSR store: #{inspect(uncovered)}"

    # every app table a store claims is a real schema
    sources =
      MapSet.new(
        for m <- modules, function_exported?(m, :__schema__, 1), do: m.__schema__(:source)
      )

    assert Enum.reject(claimed, &MapSet.member?(sources, &1)) == []
  end

  test "the known subject tables of the plan are covered" do
    claimed = claimed(:tables)

    for t <-
          ~w(events users user_properties sessions crash_occurrences release_sessions feedback_texts
                ai_requests ai_bodies script_invocations cohort_members object_refs flag_exposures),
        do: assert(MapSet.member?(claimed, t), "#{t} has no DSR store")

    apps = claimed(:app_tables)

    for t <- ~w(user_kv_entries computed_values feedback ai_conversations cohorts),
        do: assert(MapSet.member?(apps, t), "#{t} has no DSR store")
  end
end

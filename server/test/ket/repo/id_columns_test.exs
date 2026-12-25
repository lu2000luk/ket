defmodule Ket.Repo.IDColumnsTest do
  # `Ket.ID.Type` reads and writes 16 raw bytes: SQLite takes them in a text column too, Postgres refuses the first query
  use Ket.RepoCase, async: false

  # loads every module: slow on a cold, busy machine
  @tag timeout: 300_000
  test "every id field of a schema has a uuid column (a BLOB on libSQL)" do
    {:ok, modules} = :application.get_key(:ket, :modules)

    wrong =
      for m <- modules,
          Code.ensure_loaded?(m),
          function_exported?(m, :__schema__, 1),
          table = m.__schema__(:source),
          columns = columns(table),
          f <- m.__schema__(:fields),
          match?({:parameterized, {Ket.ID.Type, _}}, m.__schema__(:type, f)),
          name = to_string(m.__schema__(:field_source, f)),
          type = columns[name],
          type not in ["uuid", "BLOB"],
          uniq: true,
          do: "#{table}.#{name} is #{type}"

    assert wrong == [], "declare them with Ket.Migration.id/2 or references/2: #{inspect(wrong)}"
  end

  defp columns(table) do
    sql =
      if Repo.dialect() == :postgres,
        do:
          "SELECT column_name, data_type FROM information_schema.columns WHERE table_name = '#{table}'",
        else: "SELECT name, type FROM pragma_table_info('#{table}')"

    Map.new(Repo.query!(sql).rows, &List.to_tuple/1)
  end
end

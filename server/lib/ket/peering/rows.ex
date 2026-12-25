defmodule Ket.Peering.Rows do
  @moduledoc """
  The row format between instances (21 §8.4, §9.2): one JSON object per row and data kind with `schema_version`
  (`<major>.<minor>`). A minor version adds columns; a major one changes what a column means. On import unknown
  columns are dropped and missing ones get their default; a kind whose remote major is newer than ours is refused in
  the handshake (`unsupported/1`), the other kinds keep working.

  Bump a kind's version here when its table changes: the minor for a new column, the major for anything else.
  """
  alias Ket.Analytics.Schema
  alias Ket.Peering.Filters

  # beside the columns: an event's groups by type name (`group_0..4` are numbered per project), a user's properties
  @extra %{"events" => %{"groups" => %{}}, "users" => %{"properties" => %{}}}
  @versions Filters.tables()
            |> Map.new(fn {kind, _} -> {kind, "1.0"} end)
            |> Map.merge(%{"events" => "1.1", "users" => "1.1"})

  @doc "The row schema version this instance speaks, per kind."
  @spec versions() :: %{String.t() => String.t()}
  def versions, do: @versions

  @doc "The kinds of `remote` (`versions/0` of another instance) this instance cannot read."
  @spec unsupported(map()) :: [String.t()]
  def unsupported(remote) when is_map(remote) do
    for {kind, v} <- remote, ours = @versions[kind], major(v) > major(ours), do: kind
  end

  def unsupported(_remote), do: []

  defp major(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp major(_v), do: 0

  @doc "`row` (string keys) of `kind` as it is exported."
  @spec wrap(String.t(), map()) :: map()
  def wrap(kind, row), do: Map.put(row, "schema_version", Map.fetch!(@versions, kind))

  @doc """
  An exported row of `kind` in our columns: unknown ones dropped, missing ones defaulted. `{:error, :unsupported}`
  for a kind we do not have or a newer major.
  """
  @spec normalize(String.t(), map()) :: {:ok, map()} | {:error, :unsupported}
  def normalize(kind, %{"schema_version" => v} = row) do
    with ours when is_binary(ours) <- @versions[kind],
         true <- major(v) <= major(ours) do
      {:ok, Map.merge(defaults(kind), Map.take(row, columns(kind)))}
    else
      _ -> {:error, :unsupported}
    end
  end

  def normalize(_kind, _row), do: {:error, :unsupported}

  # env_id is always the importing env's, never the row's
  defp columns(kind),
    do: (Schema.columns(Filters.tables()[kind]) -- ["env_id"]) ++ Map.keys(extra(kind))

  defp extra(kind), do: Map.get(@extra, kind, %{})

  defp defaults(kind) do
    table = Filters.tables()[kind]

    for {name, type} <- Enum.zip(Schema.columns(table), Schema.types(table)),
        name != "env_id",
        into: extra(kind),
        do: {name, default(type)}
  end

  defp default("LowCardinality(" <> rest), do: default(rest)
  defp default("Nullable(" <> _), do: nil
  defp default("Array(" <> _), do: []
  defp default("Map(" <> _), do: %{}
  defp default("JSON" <> _), do: %{}
  defp default("Bool" <> _), do: false
  defp default("String" <> _), do: ""
  defp default("FixedString" <> _), do: ""
  defp default("Enum" <> _), do: nil
  defp default("UUID" <> _), do: "00000000-0000-0000-0000-000000000000"
  defp default(t), do: if(t =~ ~r/\A(?:U?Int|Float|Decimal)/, do: 0, else: nil)
end

defmodule Ket.Legal.Builtin do
  @moduledoc """
  The templates Ket ships (22 §12.1): `priv/legal/templates`, one per type, in English, read at compile time in the
  repo file format (`Ket.Legal.Source`). `ensure/1` gives a project its read-only rows (`ket-dpa`, …) and a new version
  when an upgrade changed a text, so documents keep the version they were issued from. Starting points, not legal
  advice: each says so in its first comment.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Legal.{Source, Template, Templates, TemplateVersion}
  alias Ket.Repo

  @prefix "ket-"
  @dir Path.expand("../../../priv/legal/templates", __DIR__)
  @paths Path.wildcard(Path.join(@dir, "*.{md,json}"))
  for p <- @paths, do: @external_resource(p)
  @files Map.new(@paths, &{Path.basename(&1), File.read!(&1)})

  def __mix_recompile__?,
    do: Path.wildcard(Path.join(@dir, "*.{md,json}")) != @paths

  @doc "The key prefix of built-in templates; other templates cannot use it."
  def prefix, do: @prefix

  @doc "The shipped templates, keys prefixed."
  @spec all() :: [Source.item()]
  def all do
    {:ok, items} = Source.parse(@files)
    Enum.map(items, &%{&1 | key: @prefix <> &1.key})
  end

  @doc "Makes the project's built-in rows match what this Ket version ships."
  @spec ensure(String.t()) :: :ok
  def ensure(project_id) do
    have =
      from(t in Template,
        left_join: v in TemplateVersion,
        on: v.template_id == t.id and v.version == t.version,
        where: t.project_id == ^project_id and t.source == "builtin",
        select: {t.key, v.digest}
      )
      |> Repo.all()
      |> Map.new()

    case Enum.reject(all(), &(have[&1.key] == &1.digest)) do
      [] -> :ok
      items -> install(project_id, items)
    end
  end

  defp install(project_id, items) do
    {:ok, _} =
      Repo.transact_write(fn ->
        for item <- items, do: Templates.put_item(project_id, "builtin", item, nil)
        {:ok, :done}
      end)

    :ok
  end
end

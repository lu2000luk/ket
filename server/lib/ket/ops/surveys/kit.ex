defmodule Ket.Ops.Surveys.Kit do
  @moduledoc false
  # surveys.create / surveys.update (19 §9.2, #376): `ui` refs (uik_ id or repo path) become checked `uik_` ids,
  # and each `custom:<name>` question gets its kit's value schema (and its settings are checked against the kit's
  # settings schema). The kit is the survey's `ui.kit`, else any survey kit of the project defining the type.
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo, UiKit}
  alias Ket.Flags.Schema
  alias Ket.UiKit.Item

  @kinds %{"template" => "survey", "kit" => "survey_kit"}

  @doc "Resolves `attrs.ui` and fills the custom questions of `attrs.questions`. `current_ui`: the stored `ui`."
  @spec prepare(String.t(), map(), map() | nil) :: {:ok, map()} | {:error, Error.t()}
  def prepare(project_id, attrs, current_ui \\ nil) do
    with {:ok, attrs} <- resolve_ui(project_id, attrs) do
      ui = if Map.has_key?(attrs, :ui), do: attrs.ui, else: current_ui
      fill_questions(project_id, attrs, ui)
    end
  end

  defp resolve_ui(project_id, %{ui: %{} = ui} = attrs) do
    Enum.reduce_while(@kinds, {:ok, %{}}, fn {k, kind}, {:ok, acc} ->
      case Map.get(ui, String.to_existing_atom(k)) || Map.get(ui, k) do
        nil -> {:cont, {:ok, acc}}
        ref -> item_id(project_id, k, kind, ref, acc)
      end
    end)
    |> case do
      {:ok, m} when m == %{} -> {:ok, %{attrs | ui: nil}}
      {:ok, m} -> {:ok, %{attrs | ui: m}}
      e -> e
    end
  end

  defp resolve_ui(_project_id, attrs), do: {:ok, attrs}

  defp item_id(project_id, k, kind, ref, acc) when is_binary(ref) do
    case UiKit.get(project_id, ref) do
      {:ok, %Item{kind: ^kind, id: id}} -> {:cont, {:ok, Map.put(acc, k, id)}}
      {:ok, %Item{}} -> {:halt, invalid("ui.#{k} must be a #{kind} item")}
      _ -> {:halt, invalid("ui.#{k}: no UI Kit item #{ref}")}
    end
  end

  defp item_id(_project_id, k, _kind, _ref, _acc),
    do: {:halt, invalid("ui.#{k} is a uik_ id or path")}

  defp fill_questions(project_id, %{questions: qs} = attrs, ui) when is_list(qs) do
    plain = Enum.map(qs, &plain/1)

    if Enum.any?(plain, &custom?/1) do
      defs = defs(project_id, ui)

      plain
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, &fill_one(&1, &2, defs))
      |> case do
        {:ok, qs} -> {:ok, %{attrs | questions: Enum.reverse(qs)}}
        e -> e
      end
    else
      {:ok, attrs}
    end
  end

  defp fill_questions(_project_id, attrs, _ui), do: {:ok, attrs}

  defp fill_one({q, i}, {:ok, acc}, defs) do
    case fill(q, defs) do
      {:ok, q} -> {:cont, {:ok, [q | acc]}}
      {:error, msg} -> {:halt, invalid("questions[#{i}]: #{msg}", "questions")}
    end
  end

  defp custom?(%{"type" => "custom:" <> _}), do: true
  defp custom?(_), do: false

  defp fill(%{"type" => "custom:" <> name} = q, defs) do
    case {defs[name], q["value_schema"]} do
      {nil, nil} ->
        {:error, "custom type #{name} is in no survey kit of the project"}

      {nil, _} ->
        {:ok, q}

      {d, _} ->
        with :ok <- settings(d["settings_schema"], q["settings"] || %{}),
             do: {:ok, Map.put(q, "value_schema", d["value_schema"])}
    end
  end

  defp fill(q, _defs), do: {:ok, q}

  defp settings(%{} = schema, settings) do
    case Schema.check(schema) do
      :ok ->
        case Schema.validate(schema, settings) do
          :ok -> :ok
          {:error, {path, msg}} -> {:error, "settings#{path} #{msg}"}
        end

      # the push check refuses such kits; an older version is not enforced
      {:error, _} ->
        :ok
    end
  end

  defp settings(_schema, _settings), do: :ok

  @doc """
  The custom types `name => %{"label", "settings_schema", "value_schema"}` of the survey's kit (its newest version),
  else of every survey kit of the project (the first defining a name wins, by path).
  """
  @spec defs(String.t(), map() | nil) :: map()
  def defs(project_id, ui) do
    kits =
      case ui do
        %{"kit" => id} when is_binary(id) ->
          Repo.all(from(i in Item, where: i.id == ^id and i.project_id == ^project_id))

        _ ->
          Repo.all(
            from(i in Item,
              where: i.project_id == ^project_id and i.kind == "survey_kit",
              order_by: [asc: i.path]
            )
          )
      end

    kits
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn i, acc ->
      case UiKit.versions(i.id, 1) do
        [v | _] -> Map.merge(acc, (v.output || %{})["kit_custom"] || %{})
        [] -> acc
      end
    end)
  end

  defp plain(%_{} = s), do: s |> Map.from_struct() |> plain()
  defp plain(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(v), do: v

  defp invalid(msg, reason \\ "ui"),
    do: {:error, Error.new(:invalid_input, msg, %{reason: reason})}
end

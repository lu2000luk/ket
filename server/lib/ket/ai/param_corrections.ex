defmodule Ket.AI.ParamCorrections do
  @moduledoc """
  Request parameters of an `openai` provider (04 §5.3, as built Milestone F): which field carries the output cap
  (`max_tokens_param`), which params are never sent (`drop_params`) and the `reasoning_effort` sent in place of the
  client's (`force_reasoning_effort`). `shape/3` merges, first set wins:

    1. what this node learned from a self-heal (`Ket.AI.Router.Health.param_shape/2`, the L1);
    2. the corrections the self-heal saved on the provider row (`ai_providers.param_corrections`, per model);
    3. the model's catalog row (its project override, `ai_catalog.override`);
    4. the provider settings (`max_tokens_param` other than `auto`, `drop_params`).

  Drops of 1 and 2 add to those of 3, else 4 (a catalog `drop_params`, even `[]`, replaces the provider's).

  The self-heal (`Ket.AI.Adapter.OpenAI.heal/4`) runs unless the provider sets `auto_correct_params: false`; when
  its retry succeeds, `save/4` stores the correction on the provider row (unless `save_auto_corrections: false`),
  audited as actor system `auto-corrected`; `undo/4` (Op `ai_providers.undo_correction`) removes it again.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.AI.{ProviderRow, Providers, Snapshot}
  alias Ket.AI.Router.Health
  alias Ket.{Error, Repo}

  @fields ~w(max_tokens_param drop_params force_reasoning_effort)
  @droppable ~w(temperature top_p reasoning_effort frequency_penalty presence_penalty seed
    parallel_tool_calls)
  @efforts ~w(none minimal low medium high xhigh)
  # corrections kept per provider; the oldest go first
  @max_models 200

  @type shape :: %{max: String.t() | nil, drop: [String.t()], effort: String.t() | nil}

  @doc "The correction fields (catalog and `param_corrections` keys)."
  def fields, do: @fields

  @doc "The params `drop_params` may list."
  def droppable, do: @droppable

  @doc "The values of `force_reasoning_effort`."
  def efforts, do: @efforts

  @doc "The effective request-param shape of `model` on provider `p` with catalog row data `catalog`."
  @spec shape(map(), String.t(), map() | nil) :: shape()
  def shape(p, model, catalog) do
    learned = Health.param_shape(p.id, model)
    saved = Map.get(Map.get(p, :param_corrections) || %{}, model) || %{}
    cat = catalog || %{}
    s = p.settings || %{}
    configured = if Map.has_key?(cat, "drop_params"), do: cat, else: s

    %{
      max:
        first([learned, saved, cat, %{"max_tokens_param" => provider_max(s)}], "max_tokens_param"),
      drop: Enum.uniq(drops(learned) ++ drops(saved) ++ drops(configured)),
      effort: first([learned, saved, cat], "force_reasoning_effort")
    }
  end

  defp first(sources, key), do: Enum.find_value(sources, & &1[key])

  defp provider_max(%{"max_tokens_param" => v}) when v in ["max_tokens", "max_completion_tokens"],
    do: v

  defp provider_max(_), do: nil

  defp drops(%{"drop_params" => l}) when is_list(l), do: l
  defp drops(_), do: []

  @doc "Whether the self-heal may retry a rejected param on provider `p` (default on)."
  @spec heal?(map()) :: boolean()
  def heal?(p), do: (p.settings || %{})["auto_correct_params"] != false

  @doc "`shape` with `correction` applied (drops add up, the other fields are replaced)."
  @spec merge(map(), map()) :: map()
  def merge(shape, correction) do
    Enum.reduce(correction, shape, fn
      {"drop_params", l}, acc -> Map.update(acc, "drop_params", l, &Enum.uniq(&1 ++ l))
      {k, v}, acc -> Map.put(acc, k, v)
    end)
  end

  @doc """
  Saves `correction` (the self-heal's, after its retry succeeded) for `model` on provider `p`'s row, with the
  heal's `warning`, unless the provider sets `save_auto_corrections: false` or the row already has it. Audited as
  `ai_providers.auto_correct` by actor system `auto-corrected`; the env snapshots reload.
  """
  @spec save(map(), String.t(), map(), String.t()) :: :ok
  def save(p, model, correction, warning) do
    s = p.settings || %{}

    if s["save_auto_corrections"] == false,
      do: :ok,
      else: persist(p.id, model, correction, warning)
  end

  # shortcut: read-modify-write without a row lock; two heals of one provider in the same instant may keep only one
  # (the other heals again on its next request). Lock the row if that ever shows up in the audit log.
  defp persist(provider_id, model, correction, warning) do
    with %ProviderRow{deleted_at: nil} = row <- Repo.get(ProviderRow, provider_id),
         all = row.param_corrections || %{},
         prev = Map.get(all, model, %{}),
         next = merge(prev, correction),
         true <- Map.take(next, @fields) != Map.take(prev, @fields) do
      entry =
        next
        |> Map.put("at", DateTime.utc_now() |> DateTime.to_iso8601())
        |> Map.put("warning", warning)

      write(row, all |> Map.put(model, entry) |> cap())

      audit(row, "ai_providers.auto_correct", "auto-corrected", %{
        "param_corrections/#{model}" => [fields(prev), fields(next)],
        "warning" => warning
      })

      :ok
    else
      _ -> :ok
    end
  end

  defp cap(all) when map_size(all) <= @max_models, do: all

  defp cap(all) do
    all
    |> Enum.sort_by(fn {_, e} -> e["at"] || "" end, :desc)
    |> Enum.take(@max_models)
    |> Map.new()
  end

  defp fields(entry) do
    case Map.take(entry, @fields) do
      e when map_size(e) == 0 -> nil
      e -> e
    end
  end

  @doc """
  Removes the saved correction of `model` on the provider `id` visible in `target` (`field`: only that one of
  #{Enum.join(@fields, ", ")}; nil: all of them), and forgets what the nodes learned for it, so the next request
  goes out as configured (and heals again if the upstream still rejects it). Returns `{entry_before, changes}`.
  """
  @spec undo(Providers.target(), String.t(), String.t(), String.t() | nil) ::
          {:ok, {map(), map()}} | {:error, Error.t()}
  def undo(target, id, model, field) do
    with {:ok, %{row: row}} <- Providers.get(target, id),
         :ok <- own(target, row),
         {:ok, prev} <- saved(row, model),
         :ok <- field_saved(prev, field) do
      all = row.param_corrections || %{}
      kept = if field, do: Map.delete(prev, field), else: %{}

      all =
        if Map.take(kept, @fields) == %{},
          do: Map.delete(all, model),
          else: Map.put(all, model, kept)

      write(row, all)
      Health.forget_param_shape(row.id, model)
      {:ok, {prev, %{"param_corrections/#{model}" => [fields(prev), fields(kept)]}}}
    end
  end

  # same rule as Providers.update: an inherited org provider is only changed at org scope
  defp own(%{project_id: pid}, %{project_id: nil}) when not is_nil(pid),
    do: {:error, Error.new(:invalid_input, "an org provider is changed at org scope")}

  defp own(_target, _row), do: :ok

  defp saved(row, model) do
    case Map.get(row.param_corrections || %{}, model) do
      %{} = e -> {:ok, e}
      _ -> {:error, Error.new(:not_found, "no saved correction for #{inspect(model)}")}
    end
  end

  defp field_saved(_prev, nil), do: :ok

  defp field_saved(prev, field) when field in @fields do
    if Map.has_key?(prev, field),
      do: :ok,
      else: {:error, Error.new(:not_found, "the correction has no #{field}")}
  end

  defp field_saved(_prev, field),
    do:
      {:error,
       Error.new(:invalid_input, "field is one of #{Enum.join(@fields, ", ")}, not #{field}")}

  defp write(row, all) do
    Repo.update_all(from(r in ProviderRow, where: r.id == ^row.id),
      set: [param_corrections: all, updated_at: DateTime.utc_now()]
    )

    Repo.after_commit(fn -> Snapshot.flush(:all, row.org_id) end)
  end

  defp audit(row, op, actor_id, changes) do
    Ket.Audit.record(%{
      org_id: row.org_id,
      project_id: row.project_id,
      env_id: row.env_id,
      actor_kind: "system",
      actor_id: actor_id,
      op: op,
      resource_type: "ai_providers",
      resource_id: row.id,
      changes: changes
    })
  end
end

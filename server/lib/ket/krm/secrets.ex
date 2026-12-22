defmodule Ket.Krm.Secrets do
  @moduledoc """
  `vault:<name>` references in a monitor's config (26 §7, #549): a string value that is only a reference is replaced
  by the env's secret of that name when Ket delivers the config to the agent. Stored versions, diffs, the audit log
  and the dashboard keep the reference. A name without a value stays as it is; the agent then refuses the version
  and says which secret to create.

  shortcut: a rotated secret reaches the agent with its next config version or restart; watch `Ket.Secrets.topic/0`
  when agents must follow within the minute.
  """

  @doc "The config with every reference replaced by its secret's current value in `env_id`."
  @spec resolve(map(), String.t()) :: map()
  def resolve(config, env_id) do
    if refs?(config) do
      %{project_id: project_id} = Ket.Tenancy.get_environment(env_id)
      walk(config, &value(&1, project_id, env_id))
    else
      config
    end
  end

  defp refs?("vault:" <> _), do: true
  defp refs?(m) when is_map(m), do: Enum.any?(m, fn {_, v} -> refs?(v) end)
  defp refs?(l) when is_list(l), do: Enum.any?(l, &refs?/1)
  defp refs?(_), do: false

  defp walk(m, f) when is_map(m), do: Map.new(m, fn {k, v} -> {k, walk(v, f)} end)
  defp walk(l, f) when is_list(l), do: Enum.map(l, &walk(&1, f))
  defp walk("vault:" <> name, f), do: f.(name)
  defp walk(v, _f), do: v

  defp value(name, project_id, env_id) do
    case Ket.Secrets.value(project_id, env_id, name) do
      {:ok, v} -> v
      {:error, _} -> "vault:" <> name
    end
  end
end

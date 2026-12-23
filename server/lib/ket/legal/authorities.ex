defmodule Ket.Legal.Authorities do
  @moduledoc """
  Who signs for the owner (22 §12, §14.1): the members listed in `legal_settings.signing_authorities`, the signature
  each of them may store (used by hand, or by itself when they allowed `auto`), and the project's seal key. The stored
  signatures and the key are the sealed part of the settings row.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo, Tenancy}
  alias Ket.Legal.{Documents, Sealed, Settings}

  @doc """
  Whether member `id` may sign for the owner now: listed, enabled, and still with a role in the project. Nothing takes
  who left off the list.
  """
  @spec member?(Settings.t(), String.t() | nil) :: boolean()
  def member?(settings, id) do
    with true <- id in settings.signing_authorities,
         %{org_id: org} <- Tenancy.get_project(settings.project_id) do
      Tenancy.member_roles(id, org, settings.project_id) != []
    else
      _ -> false
    end
  end

  @doc "The stored signature of a member, nil without one."
  @spec signature(Settings.t(), String.t()) :: {:ok, map() | nil} | {:error, Error.t()}
  def signature(settings, id),
    do: with({:ok, s} <- Sealed.open(settings), do: {:ok, s["signatures"][id]})

  @doc "The seal key and certificates, nil without a seal."
  @spec seal(Settings.t()) :: {:ok, map() | nil} | {:error, Error.t()}
  def seal(%{seal: nil}), do: {:ok, nil}
  def seal(settings), do: with({:ok, s} <- Sealed.open(settings), do: {:ok, s["seal"]})

  @doc "Stores (or with nil removes) the signature of a member."
  @spec put_signature(String.t(), String.t(), map() | nil) :: :ok | {:error, Error.t()}
  def put_signature(project_id, member_id, sig) do
    change(project_id, [], fn s ->
      all = s["signatures"] || %{}
      all = if sig, do: Map.put(all, member_id, sig), else: Map.delete(all, member_id)
      Map.put(s, "signatures", all)
    end)
  end

  @doc "Stores (or with nil removes) the seal: its key, and the public facts beside it."
  @spec put_seal(String.t(), map() | nil, map() | nil) :: :ok | {:error, Error.t()}
  def put_seal(project_id, secret, public),
    do: change(project_id, [seal: public], &Map.put(&1, "seal", secret))

  # read, change, seal, and write only over what was read
  defp change(project_id, set, fun) do
    with {:ok, row} <- row(project_id),
         {:ok, old} <- Sealed.open(row),
         {:ok, sealed} <- Sealed.seal(fun.(old), row.id) do
      q = from(s in Settings, where: s.id == ^row.id)

      q =
        if row.sealed,
          do: where(q, [s], s.sealed == ^row.sealed),
          else: where(q, [s], is_nil(s.sealed))

      set = set ++ [sealed: sealed.sealed, kid: sealed.kid, updated_at: DateTime.utc_now()]

      case Repo.update_all(q, set: set) do
        {1, _} ->
          :ok

        _ ->
          {:error,
           Error.new(:conflict, "the legal settings changed at the same moment: try again")}
      end
    end
  end

  defp row(project_id) do
    case Documents.settings(project_id) do
      %{id: nil} = s -> s |> Settings.changeset(%{}) |> Repo.insert() |> inserted()
      s -> {:ok, s}
    end
  end

  defp inserted({:ok, _} = ok), do: ok

  defp inserted(_),
    do: {:error, Error.new(:conflict, "the legal settings changed at the same moment: try again")}
end

defmodule Ket.Feedback.DSRStore do
  @moduledoc """
  DSR store `app:feedback` (06 §5.6.2): the person's feedback rows (matched by `user_id`, `app_user_id` or
  `anonymous_id`) and their screenshots. Export decrypts the contact email; erasure deletes the screenshot objects,
  then the rows. The ClickHouse mirrors are `ch:feedback_texts`.
  """
  @behaviour Ket.Compliance.DSR.Store

  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.{ExportSink, Subject}
  alias Ket.Feedback.Entry
  alias Ket.Repo

  @fields ~w(id source kind rating rating_scale sentiment_value sentiment_label message url user_id app_user_id
             anonymous_id session_id crash_id issue_id category tags status metadata inserted_at updated_at)a

  @impl true
  def name, do: "app:feedback"

  @impl true
  def mode, do: :immediate

  @impl true
  def app_tables, do: ~w(feedback)

  @impl true
  def export(%Subject{} = s, sink) do
    rows = Repo.all(query(s))

    :ok =
      ExportSink.write(
        sink,
        name(),
        Enum.map(rows, &(&1 |> Map.take(@fields) |> Map.put(:contact_email, email(&1))))
      )

    keys = for %{screenshot_key: k} <- rows, is_binary(k), do: k
    with {:ok, _} <- ExportSink.add_objects(sink, keys), do: {:ok, length(rows)}
  end

  @impl true
  def erase(subjects, _opts) do
    Enum.reduce_while(subjects, {:ok, 0}, fn s, {:ok, n} ->
      # the rows are the only record of the screenshot keys: they go only once every object did
      if s |> query() |> select_keys() |> Repo.all() |> Enum.all?(&deleted?/1) do
        {d, _} = Repo.delete_all(query(s))
        {:cont, {:ok, n + d}}
      else
        {:halt, {:error, Ket.Error.new(:unavailable, "feedback screenshots not deleted")}}
      end
    end)
  end

  defp select_keys(q), do: from(e in q, select: e.screenshot_key)

  defp deleted?(nil), do: true
  defp deleted?(key), do: Ket.Storage.delete(key) in [:ok, {:error, :invalid_key}]

  @impl true
  def verify(s, _opts), do: {:ok, Repo.aggregate(query(s), :count)}

  @impl true
  def restrict(_s, _on), do: :unsupported

  defp query(%Subject{env_id: env} = s) do
    from(e in Entry,
      where:
        e.env_id == ^env and
          (e.user_id in ^s.user_ids or e.app_user_id in ^s.app_user_ids or
             e.anonymous_id in ^s.anonymous_ids)
    )
  end

  defp email(%Entry{contact_email: nil}), do: nil

  defp email(%Entry{contact_email: c, id: id}) do
    case Ket.Vault.decrypt(c, "feedback:" <> id) do
      {:ok, v} -> v
      _ -> nil
    end
  end
end

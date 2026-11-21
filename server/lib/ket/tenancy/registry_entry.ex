defmodule Ket.Tenancy.RegistryEntry do
  @moduledoc false
  use Ecto.Schema

  import Ecto.Changeset

  @kinds [:platform, :device_type, :feedback_source]
  @max_per_kind 64

  # 01 §4.8 built-in defaults: {key, category}; label is the capitalised key
  @builtins %{
    platform: [
      {"web", "client"},
      {"ios", "client"},
      {"android", "client"},
      {"server", "server"},
      {"desktop", "client"},
      {"other", "other"}
    ],
    device_type: for(k <- ~w(desktop mobile tablet bot server other), do: {k, nil}),
    feedback_source: for(k <- ~w(widget api crash_dialog survey estimated email), do: {k, nil})
  }

  def kinds, do: @kinds
  def max_per_kind, do: @max_per_kind

  @doc "Rows seeded into a new project."
  def builtin_rows(project_id, now) do
    for {kind, entries} <- @builtins, {key, category} <- entries do
      %{
        project_id: project_id,
        kind: kind,
        key: key,
        label: key |> String.replace("_", " ") |> String.capitalize(),
        category: category,
        builtin: true,
        inserted_at: now,
        updated_at: now
      }
    end
  end

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  schema "registries" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :kind, Ecto.Enum, values: @kinds, primary_key: true
    field :key, :string, primary_key: true
    field :label, :string
    field :icon, :string
    field :category, :string
    field :builtin, :boolean, default: false
    field :archived_at, :utc_datetime_usec
    timestamps()
  end

  # key and kind identify the row: they are only cast on insert
  def changeset(entry, attrs) do
    fields = if Ecto.get_meta(entry, :state) == :built, do: [:project_id, :kind, :key], else: []

    entry
    |> cast(attrs, fields ++ [:label, :icon, :category])
    |> validate_required([:project_id, :kind, :key, :label])
    |> validate_format(:key, ~r/\A[a-z][a-z0-9_]{0,31}\z/)
    |> validate_length(:label, max: 40)
    |> validate_length(:icon, max: 16)
    |> validate_length(:category, max: 32)
    |> default_category()
    |> foreign_key_constraint(:project_id)
  end

  # a custom platform is category `other`, hence not public-key-bindable until an admin marks it `client`
  defp default_category(cs) do
    if get_field(cs, :kind) == :platform do
      cs
      |> put_change(:category, get_field(cs, :category) || "other")
      |> validate_inclusion(:category, ~w(client server other))
    else
      cs
    end
  end

  def archive_changeset(entry) do
    cs = change(entry, archived_at: DateTime.utc_now())
    if entry.builtin, do: add_error(cs, :key, "built-in entries cannot be archived"), else: cs
  end
end

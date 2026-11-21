defmodule Ket.Pipelines.Destination do
  @moduledoc """
  A batch export (`export_destinations`, 02 §12.1): where, what and how often one environment exports.

  `kind: :s3`: `url` is the bucket URL with an optional key prefix (`https://bucket.s3.eu-west-1.amazonaws.com/ket`,
  `https://<account>.r2.cloudflarestorage.com/bucket/ket`, `https://storage.googleapis.com/bucket/ket` with HMAC
  keys). `kind: :file`: `url` is a relative path under ClickHouse's `user_files`, accepted only when
  `config :ket, Ket.Pipelines, allow_file_destinations: true` (tests and local setups).
  """
  use Ket.ID.Schema, prefix: "whk"

  alias Ket.Pipelines.Export

  @type t :: %__MODULE__{}

  @derive {Inspect, except: [:access_key_id, :secret_access_key]}
  schema "export_destinations" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :kind, Ecto.Enum, values: [:s3, :file]
    field :url, :string
    field :access_key_id, :string, redact: true
    field :secret_access_key, :string, redact: true
    field :tables, Ket.Types.JSON
    field :interval, Ecto.Enum, values: [:hour, :day]
    field :description, :string
    field :enabled, :boolean, default: true
    field :next_window_at, :utc_datetime_usec
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  # no userinfo, query, fragment, percent-escapes, quotes or glob characters (`{} * ?` mean globs to s3())
  @s3_url ~r|\Ahttps?://[A-Za-z0-9.\-]+(:[0-9]{1,5})?(/[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*)*/?\z|
  @file_url ~r{\A[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*(/[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*)*\z}
  @key ~r|\A[A-Za-z0-9+/=_.\-]{1,512}\z|

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [
      :kind,
      :url,
      :access_key_id,
      :secret_access_key,
      :tables,
      :interval,
      :description,
      :enabled
    ])
    |> validate_required([:kind, :url, :tables, :interval])
    |> validate_length(:url, max: 1024)
    |> validate_length(:description, max: 1000)
    |> validate_format(:access_key_id, @key, message: "has invalid characters")
    |> validate_format(:secret_access_key, @key, message: "has invalid characters")
    |> validate_change(:tables, fn :tables, tables ->
      if is_list(tables) and tables != [] and tables == Enum.uniq(tables) and
           Enum.all?(tables, &(&1 in Export.tables())),
         do: [],
         else: [
           tables: "must be a list of distinct #{Enum.join(Export.tables(), ", ")}"
         ]
    end)
    |> validate_target()
  end

  defp validate_target(%{valid?: false} = cs), do: cs

  defp validate_target(cs) do
    d = apply_changes(cs)

    cond do
      d.kind == :s3 and (is_nil(d.access_key_id) or is_nil(d.secret_access_key)) ->
        add_error(cs, :access_key_id, "access_key_id and secret_access_key are required")

      d.kind == :file and d.access_key_id != nil ->
        add_error(cs, :access_key_id, "a file destination takes no credentials")

      true ->
        case check_target(d) do
          :ok -> cs
          {:error, message} -> add_error(cs, :url, message)
        end
    end
  end

  @doc """
  Checks the destination address before it is stored and again before every run (ClickHouse makes the request,
  so the host must pass the egress guard first): the URL shape, then `Ket.Egress.resolve/2` with the pipeline
  egress options. `{:error, message}` never carries the credentials.
  """
  @spec check_target(t()) :: :ok | {:error, String.t()}
  def check_target(%__MODULE__{kind: :s3, url: url}) when is_binary(url) do
    with true <- url =~ @s3_url,
         {:ok, uri} <- Ket.Egress.parse(url),
         {:ok, _ip} <- Ket.Egress.resolve(uri, Ket.Pipelines.egress_opts()) do
      :ok
    else
      {:error, {:blocked, reason}} ->
        {:error, "destination address is blocked (#{reason})"}

      {:error, :nxdomain} ->
        {:error, "destination host does not resolve"}

      _ ->
        {:error, "must be an http(s) bucket URL without query, credentials or special characters"}
    end
  end

  def check_target(%__MODULE__{kind: :file, url: url}) when is_binary(url) do
    cond do
      not Keyword.get(
        Application.get_env(:ket, Ket.Pipelines, []),
        :allow_file_destinations,
        false
      ) ->
        {:error, "file destinations are not enabled on this install"}

      url =~ @file_url ->
        :ok

      true ->
        {:error, "must be a relative path of plain segments"}
    end
  end

  def check_target(_), do: {:error, "invalid destination"}
end

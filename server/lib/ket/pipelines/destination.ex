defmodule Ket.Pipelines.Destination do
  @moduledoc """
  A batch export (`export_destinations`, 02 §12.1): where, what and how often one environment exports.

  `kind` (stored in the `provider` column; the old `kind` column keeps `s3` for every remote kind and `file`):

  - `s3`: `url` is the bucket URL with an optional key prefix (`https://bucket.s3.eu-west-1.amazonaws.com/ket`,
    `https://<account>.r2.cloudflarestorage.com/bucket/ket`, MinIO), `access_key_id` / `secret_access_key`,
    optional `region` (SigV4 region for the probe; derived from the host otherwise).
  - `gcs`: Google Cloud Storage through its S3 interoperability API with HMAC keys: `url` is
    `https://storage.googleapis.com/<bucket>[/prefix]`, `access_key_id` / `secret_access_key` are the HMAC pair.
  - `azure`: Azure Blob Storage through ClickHouse `azureBlobStorage`: `url` is
    `https://<account>.blob.core.windows.net/<container>[/prefix]`, `access_key_id` is the account name and
    `secret_access_key` the account key (base64).
  - `http`: `INSERT INTO FUNCTION url(...)`: ClickHouse POSTs each file's body to `url` (query string allowed;
    `{}` and `|` are refused, they are url() patterns); optional `access_key_id` / `secret_access_key` are sent
    as HTTP Basic credentials. The path template does not apply; every table and window goes to the same URL.
  - `file`: `url` is a relative path under ClickHouse's `user_files`, accepted only when
    `config :ket, Ket.Pipelines, allow_file_destinations: true` (tests and local setups).

  Output: `format` `parquet` (default; `compression` is Parquet's internal codec, default zstd), `csv`
  (`CSVWithNames`) or `jsonl` (`JSONEachRow`), whose `compression` (`none`, `gzip`, `zstd`) is the file's
  (`.csv.gz`, `.jsonl.zst`; ClickHouse picks the codec from the extension). `path_template` (default
  `{table}/dt={date}/hour={hour}`) places the files under the prefix; placeholders `{table}`, `{date}`, `{year}`,
  `{month}`, `{day}`, `{hour}`, `{env_id}`, `{interval}`, otherwise plain path characters. Every window and table
  needs its own directory (the files and `_manifest.json` are named by run, not table), so a template must hold
  `{table}` when more than one table is exported, the window's date (`{date}` or `{year}`, `{month}` and `{day}`)
  and, for an hourly destination, `{hour}`. An `http` csv/jsonl destination defaults `compression` to `none`.

  Selection: `columns` (`%{table => [column]}`) exports only those columns of a table; `filters`
  (`%{table => [%{column, op, value}]}`, ops `eq neq in not_in gt gte lt lte contains`) keeps only matching rows.
  Both are checked for shape here and against the table's actual columns (the allowlist ClickHouse reports for
  the export's SELECT) at run time; filter values are always bound parameters.
  """
  use Ket.ID.Schema, prefix: "whk"

  alias Ket.Pipelines.Export

  @type t :: %__MODULE__{}

  @kinds [:s3, :gcs, :azure, :http, :file]
  @ops ~w(eq neq in not_in gt gte lt lte contains)
  @placeholders ~w(table date year month day hour env_id interval)

  @derive {Inspect, except: [:access_key_id, :secret_access_key]}
  schema "export_destinations" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :kind, Ecto.Enum, values: @kinds, source: :provider
    # the storage family the original `kind` column holds (its CHECK allows s3 and file only)
    field :family, Ecto.Enum, values: [:s3, :file], source: :kind
    field :url, :string
    field :access_key_id, :string, redact: true
    field :secret_access_key, :string, redact: true
    field :region, :string
    field :tables, Ket.Types.JSON
    field :interval, Ecto.Enum, values: [:hour, :day]
    field :format, Ecto.Enum, values: [:parquet, :csv, :jsonl], default: :parquet
    field :compression, Ecto.Enum, values: [:none, :gzip, :zstd], default: :zstd
    field :columns, Ket.Types.JSON
    field :filters, Ket.Types.JSON
    field :path_template, :string
    field :description, :string
    field :enabled, :boolean, default: true
    field :next_window_at, :utc_datetime_usec
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "The destination kinds."
  def kinds, do: @kinds

  @doc "The filter operators."
  def filter_ops, do: @ops

  @doc "The default path template."
  def default_template, do: "{table}/dt={date}/hour={hour}"

  # no userinfo, query, fragment, percent-escapes, quotes or glob characters (`{} * ?` mean globs to s3())
  @s3_url ~r|\Ahttps?://[A-Za-z0-9.\-]+(:[0-9]{1,5})?(/[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*)*/?\z|
  @azure_url ~r|\Ahttps://([a-z0-9]{3,24})\.blob\.core\.windows\.net/([a-z0-9][a-z0-9\-]{2,62})(/[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*)*/?\z|
  # url(): no userinfo, fragment, whitespace, quotes, backslash or the `{}` / `|` patterns
  @http_url ~r/\Ahttps?:\/\/[A-Za-z0-9.\-]+(:[0-9]{1,5})?(\/[^\s{}|'"\\#@]*)?(\?[^\s{}|'"\\#]*)?\z/
  @file_url ~r{\A[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*(/[A-Za-z0-9_\-=][A-Za-z0-9._\-=]*)*\z}
  @key ~r|\A[A-Za-z0-9+/=_.\-]{1,512}\z|
  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @segment ~r/\A(?:[A-Za-z0-9._\-=]|\{(?:#{Enum.join(@placeholders, "|")})\})+\z/
  @region ~r/\A[a-z0-9\-]{1,32}\z/

  @doc false
  def changeset(d, attrs) do
    d
    |> cast(attrs, [
      :kind,
      :url,
      :access_key_id,
      :secret_access_key,
      :region,
      :tables,
      :interval,
      :format,
      :compression,
      :columns,
      :filters,
      :path_template,
      :description,
      :enabled
    ])
    |> drop_moved_credentials()
    |> validate_required([:kind, :url, :tables, :interval])
    |> validate_length(:url, max: 1024)
    |> validate_length(:description, max: 1000)
    |> validate_length(:path_template, max: 512)
    |> validate_format(:access_key_id, @key, message: "has invalid characters")
    |> validate_format(:secret_access_key, @key, message: "has invalid characters")
    |> validate_format(:region, @region, message: "must be a region name like eu-west-1")
    |> validate_change(:tables, fn :tables, tables ->
      if is_list(tables) and tables != [] and tables == Enum.uniq(tables) and
           Enum.all?(tables, &(&1 in Export.tables())),
         do: [],
         else: [tables: "must be a list of distinct #{Enum.join(Export.tables(), ", ")}"]
    end)
    |> validate_change(:path_template, fn :path_template, t ->
      if template?(t),
        do: [],
        else: [
          path_template:
            "must be path segments of letters, digits, ._-= and the placeholders {#{Enum.join(@placeholders, "}, {")}}"
        ]
    end)
    |> validate_change(:columns, &validate_columns/2)
    |> validate_change(:filters, &validate_filters/2)
    |> default_http_compression()
    |> put_family()
    |> validate_target()
  end

  # credentials are write-only: a stored secret never follows the destination to another kind or host
  defp drop_moved_credentials(%{data: %{id: nil}} = cs), do: cs

  defp drop_moved_credentials(cs) do
    endpoint = &(&1 && Map.take(URI.parse(&1), [:scheme, :host, :port]))

    if get_field(cs, :kind) != cs.data.kind or
         endpoint.(get_field(cs, :url)) != endpoint.(cs.data.url),
       do: Enum.reduce([:access_key_id, :secret_access_key], cs, &drop_unless_passed/2),
       else: cs
  end

  defp drop_unless_passed(field, cs) do
    if Map.has_key?(cs.params || %{}, Atom.to_string(field)),
      do: cs,
      else: put_change(cs, field, nil)
  end

  defp put_family(cs) do
    case get_field(cs, :kind) do
      :file -> put_change(cs, :family, :file)
      nil -> cs
      _ -> put_change(cs, :family, :s3)
    end
  end

  # http sends csv / jsonl uncompressed: an unset compression means none there, not the zstd default
  defp default_http_compression(cs) do
    if get_field(cs, :kind) == :http and get_field(cs, :format) != :parquet and
         not Map.has_key?(cs.params || %{}, "compression"),
       do: put_change(cs, :compression, :none),
       else: cs
  end

  defp template?(t) when is_binary(t) do
    segs = String.split(t, "/")
    segs != [] and Enum.all?(segs, &(&1 =~ @segment and &1 not in [".", ".."]))
  end

  defp template?(_), do: false

  defp validate_columns(:columns, nil), do: []

  defp validate_columns(:columns, cols) when is_map(cols) do
    ok? =
      Enum.all?(cols, fn {table, list} ->
        table in Export.tables() and is_list(list) and list != [] and length(list) <= 200 and
          list == Enum.uniq(list) and Enum.all?(list, &ident?/1)
      end)

    if ok?,
      do: [],
      else: [columns: "must map export tables to non-empty lists of distinct column names"]
  end

  defp validate_columns(:columns, _), do: [columns: "must be an object of table => [column]"]

  defp validate_filters(:filters, nil), do: []

  defp validate_filters(:filters, filters) when is_map(filters) do
    ok? =
      Enum.all?(filters, fn {table, list} ->
        table in Export.tables() and is_list(list) and length(list) <= 20 and
          Enum.all?(list, &filter?/1)
      end)

    if ok?,
      do: [],
      else: [
        filters:
          "must map export tables to lists (at most 20) of {column, op, value}, op one of #{Enum.join(@ops, ", ")}; in/not_in take a list of at most 1000 scalars"
      ]
  end

  defp validate_filters(:filters, _), do: [filters: "must be an object of table => [filter]"]

  defp filter?(%{"column" => c, "op" => op} = f) when op in ~w(in not_in) do
    ident?(c) and map_size(f) == 3 and is_list(f["value"]) and f["value"] != [] and
      length(f["value"]) <= 1000 and Enum.all?(f["value"], &scalar?/1)
  end

  defp filter?(%{"column" => c, "op" => op} = f) when op in @ops,
    do: ident?(c) and map_size(f) == 3 and scalar?(f["value"])

  defp filter?(_), do: false

  defp scalar?(v),
    do: (is_binary(v) and byte_size(v) <= 1024) or is_number(v) or is_boolean(v)

  defp ident?(c), do: is_binary(c) and c =~ @ident

  defp validate_target(%{valid?: false} = cs), do: cs

  defp validate_target(cs) do
    d = apply_changes(cs)

    case setting_error(d) || template_error(d) do
      {field, message} ->
        add_error(cs, field, message)

      nil ->
        case check_target(d) do
          :ok -> cs
          {:error, message} -> add_error(cs, :url, message)
        end
    end
  end

  # credentials and options that do not fit the kind
  defp setting_error(%{kind: kind, access_key_id: k, secret_access_key: s})
       when kind in [:s3, :gcs, :azure] and (is_nil(k) or is_nil(s)),
       do: {:access_key_id, "access_key_id and secret_access_key are required"}

  defp setting_error(%{kind: :http, access_key_id: k, secret_access_key: s})
       when is_nil(k) != is_nil(s),
       do: {:access_key_id, "access_key_id and secret_access_key go together"}

  defp setting_error(%{kind: :file, access_key_id: k}) when k != nil,
    do: {:access_key_id, "a file destination takes no credentials"}

  defp setting_error(%{kind: :azure, secret_access_key: s}) when is_binary(s) do
    if Base.decode64(s) == :error, do: {:secret_access_key, "must be the base64 account key"}
  end

  defp setting_error(%{kind: :http, format: f, compression: c}) when f != :parquet and c != :none,
    do: {:compression, "an http destination sends csv and jsonl uncompressed"}

  defp setting_error(_d), do: nil

  # http has no path; elsewhere two tables or windows in one directory overwrite each other's files and manifest
  defp template_error(%{kind: :http}), do: nil

  defp template_error(%{path_template: t, tables: tables, interval: interval}) do
    t = t || default_template()
    has = &String.contains?(t, "{" <> &1 <> "}")
    date? = has.("date") or Enum.all?(~w(year month day), has)

    cond do
      length(tables) > 1 and not has.("table") ->
        {:path_template, "must contain {table} when more than one table is exported"}

      not date? ->
        {:path_template, "must contain {date} or {year}, {month} and {day}"}

      interval == :hour and not has.("hour") ->
        {:path_template, "must contain {hour} for an hourly destination"}

      true ->
        nil
    end
  end

  @doc """
  Checks the destination address before it is stored and again before every run (ClickHouse makes the request,
  so the host must pass the egress guard first): the URL shape, then `Ket.Egress.resolve/2` with the pipeline
  egress options. `{:error, message}` never carries the credentials.
  """
  @spec check_target(t()) :: :ok | {:error, String.t()}
  def check_target(%__MODULE__{kind: kind, url: url})
      when kind in [:s3, :gcs] and is_binary(url) do
    cond do
      not (url =~ @s3_url) ->
        {:error, "must be an http(s) bucket URL without query, credentials or special characters"}

      kind == :gcs and not String.starts_with?(url, "https://storage.googleapis.com/") ->
        {:error, "a gcs destination is https://storage.googleapis.com/<bucket>[/prefix]"}

      true ->
        egress(url)
    end
  end

  def check_target(%__MODULE__{kind: :azure, url: url}) when is_binary(url) do
    if url =~ @azure_url,
      do: egress(url),
      else:
        {:error,
         "must be https://<account>.blob.core.windows.net/<container>[/prefix] without query or special characters"}
  end

  def check_target(%__MODULE__{kind: :http, url: url}) when is_binary(url) do
    if url =~ @http_url,
      do: egress(url),
      else:
        {:error,
         "must be an http(s) URL without credentials, fragment, quotes, whitespace or the url() patterns {} |"}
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

  defp egress(url) do
    with {:ok, uri} <- Ket.Egress.parse(url),
         {:ok, _ip} <- Ket.Egress.resolve(uri, Ket.Pipelines.egress_opts()) do
      :ok
    else
      {:error, {:blocked, reason}} -> {:error, "destination address is blocked (#{reason})"}
      {:error, :nxdomain} -> {:error, "destination host does not resolve"}
      _ -> {:error, "invalid destination URL"}
    end
  end
end

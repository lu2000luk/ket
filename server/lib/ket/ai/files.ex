defmodule Ket.AI.Files do
  @moduledoc """
  The AI Files API (04 §25.6, #166): uploads kept in `Ket.Storage` under `<org>/<prj>/<env>/ai-files/<yyyy>/<mm>/`
  with a row in `ai_files`, readable by id from `/ai/v1/files`, batches (`input_file_id`, and the output and error
  files Ket writes) and the `ai_files.*` Ops.

    * Purposes: `batch`, `vision`, `user_data`, `assistants`, `fine-tune`, `evals` (uploads) and `batch_output`
      (written by Ket only). A `batch` file is validated at upload: UTF-8 JSONL, at most 50 000 lines, each an object
      with a unique string `custom_id`, `method: "POST"`, a string `url` and an object `body`.
    * Size: `config :ket, Ket.AI, max_file_bytes:` (default 100 MB) per upload (batch outputs are never refused);
      a `vk` key's live uploads hold at most `vk_max_file_bytes` (default 1 GiB, else `429 rate_limited`).
    * Visibility: any `sk` key of the environment and members (Ops) see every file; a `vk` key sees the files it
      created (anything else is `404 not_found`).
    * Retention: `expires_after: {anchor: "created_at", seconds}` (1 hour to 30 days) per file; else the env
      setting `settings.ai.files_retention_days` (1..3650, default none: kept until deleted); batch outputs expire
      after 30 days, and so do `vk` uploads without either. The daily `Ket.AI.Jobs.PruneFiles` deletes expired files,
      except the input of a running batch, which also cannot be deleted (`409 conflict`).
  """
  import Ecto.Query

  alias Ket.AI.{Batch, StoredFile, Usage}
  alias Ket.{Error, Repo, Storage}

  @kind "ai-files"
  @upload_purposes ~w(batch vision user_data assistants fine-tune evals)
  @max_lines 50_000
  @default_max_bytes 100 * 1_048_576
  @output_ttl_s 30 * 86_400
  # a public vk key's uploads: total live bytes (config `vk_max_file_bytes`) and default retention
  @default_vk_bytes 1_073_741_824
  @vk_ttl_s 30 * 86_400
  # a batch's input file is kept (not deleted, not pruned) while the batch runs
  @active_batch ~w(validating in_progress finalizing cancelling)a

  @type owner :: %{kind: :sk | :vk | :member | :system, key_id: String.t() | nil}
  @type scope :: %{org_id: String.t(), project_id: String.t(), env_id: String.t()}

  @doc "The purposes a client may upload."
  def purposes, do: @upload_purposes

  @doc "The upload size cap in bytes."
  def max_bytes,
    do: Keyword.get(Application.get_env(:ket, Ket.AI, []), :max_file_bytes, @default_max_bytes)

  @doc """
  Stores a file. `data` is the bytes, `attrs`: `purpose`, `filename`, `content_type`, optional `expires_after`
  (`%{"anchor" => "created_at", "seconds" => n}`; else the environment's `files_retention_days`). `batch_output` is allowed only for `owner.kind == :system`.
  """
  @spec create(scope(), owner(), binary(), map()) :: {:ok, StoredFile.t()} | {:error, Error.t()}
  def create(scope, owner, data, attrs) when is_binary(data) do
    purpose = attrs[:purpose]

    with :ok <- purpose_ok(purpose, owner),
         :ok <- size_ok(data, purpose),
         :ok <- quota_ok(owner, scope.env_id, data),
         {:ok, lines} <- content_ok(purpose, data),
         {:ok, ttl} <- ttl(attrs[:expires_after], purpose, env_settings(scope.env_id), owner) do
      now = DateTime.utc_now()
      id = Ket.ID.generate("file")
      key = Storage.key(scope, @kind, id, ext(attrs[:filename]), now)

      case Storage.put(key, data) do
        {:ok, _} ->
          row = %StoredFile{
            id: id,
            env_id: scope.env_id,
            key_id: owner[:key_id],
            owner: Atom.to_string(owner.kind),
            purpose: purpose,
            filename: filename(attrs[:filename], purpose),
            bytes: byte_size(data),
            mime: mime(attrs[:content_type], purpose),
            sha256: Base.encode16(:crypto.hash(:sha256, data), case: :lower),
            storage_key: key,
            lines: lines,
            expires_at: ttl && DateTime.add(now, ttl, :second)
          }

          {:ok, Repo.insert!(row)}

        {:error, _} ->
          {:error, Error.new(:internal, "the file could not be stored")}
      end
    end
  end

  defp env_settings(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      %{settings: s} -> s
      _ -> nil
    end
  end

  defp purpose_ok("batch_output", %{kind: :system}), do: :ok

  defp purpose_ok(p, _owner) when p in @upload_purposes, do: :ok

  defp purpose_ok(_, _),
    do: bad("purpose is one of #{Enum.join(@upload_purposes, ", ")}")

  defp size_ok("", _purpose), do: bad("the file is empty")

  # Ket's own batch output is never refused for size: it holds results the provider was paid for
  defp size_ok(_data, "batch_output"), do: :ok

  defp size_ok(data, _purpose) do
    if byte_size(data) <= max_bytes(),
      do: :ok,
      else: {:error, Error.new(:payload_too_large, "the file is over #{max_bytes()} bytes")}
  end

  defp quota_ok(%{kind: :vk, key_id: k}, env_id, data) do
    now = DateTime.utc_now()

    max =
      Keyword.get(Application.get_env(:ket, Ket.AI, []), :vk_max_file_bytes, @default_vk_bytes)

    used =
      Repo.one(
        from(f in StoredFile,
          where:
            f.env_id == ^env_id and f.key_id == ^k and f.owner == "vk" and
              (is_nil(f.expires_at) or f.expires_at > ^now),
          select: type(sum(f.bytes), :integer)
        )
      ) || 0

    if used + byte_size(data) <= max,
      do: :ok,
      else:
        {:error,
         Error.new(:rate_limited, "a vk key's files hold at most #{max} bytes", %{
           reason: "file_quota"
         })}
  end

  defp quota_ok(_owner, _env_id, _data), do: :ok

  defp content_ok("batch", data) do
    with {:ok, lines} <- batch_lines(data), do: {:ok, length(lines)}
  end

  defp content_ok(_purpose, _data), do: {:ok, nil}

  @doc """
  The requests of a `batch` file (04 §25.6): `{:ok, [%{"custom_id", "method", "url", "body"}]}` in file order, or
  `invalid_input` naming the first bad line (1-based).
  """
  @spec batch_lines(binary()) :: {:ok, [map()]} | {:error, Error.t()}
  def batch_lines(data) do
    if String.valid?(data) do
      data
      |> String.split(["\r\n", "\n"])
      |> Enum.with_index(1)
      |> Enum.reject(fn {l, _} -> String.trim(l) == "" end)
      |> then(&if(length(&1) > @max_lines, do: :too_many, else: &1))
      |> case do
        :too_many -> bad("a batch file has at most #{@max_lines} requests")
        [] -> bad("the batch file has no requests")
        lines -> parse_lines(lines)
      end
    else
      bad("a batch file is UTF-8 JSONL")
    end
  end

  defp parse_lines(lines) do
    lines
    |> Enum.reduce_while({:ok, [], MapSet.new()}, &parse_line/2)
    |> case do
      {:ok, acc, _} -> {:ok, Enum.reverse(acc)}
      e -> e
    end
  end

  defp parse_line({l, n}, {:ok, acc, ids}) do
    # the proxy's decoder (`null` is `:null`), so bodies re-encode with `:json` unchanged
    case Usage.decode(l) do
      %{"custom_id" => id, "method" => "POST", "url" => url, "body" => %{}} = r
      when is_binary(id) and id != "" and byte_size(id) <= 512 and is_binary(url) ->
        if MapSet.member?(ids, id),
          do: {:halt, bad("line #{n}: custom_id #{inspect(id)} is not unique")},
          else:
            {:cont,
             {:ok, [Map.take(r, ~w(custom_id method url body)) | acc], MapSet.put(ids, id)}}

      _ ->
        {:halt,
         bad(
           "line #{n}: each line is a JSON object with a unique custom_id, method POST, a url and a body object"
         )}
    end
  end

  defp ttl(%{"anchor" => "created_at", "seconds" => s}, _purpose, _settings, _owner)
       when is_integer(s) and s >= 3600 and s <= 2_592_000,
       do: {:ok, s}

  defp ttl(nil, "batch_output", _settings, _owner), do: {:ok, @output_ttl_s}

  defp ttl(nil, _purpose, settings, owner) do
    case settings do
      %{"ai" => %{"files_retention_days" => d}} when is_integer(d) and d in 1..3650 ->
        {:ok, d * 86_400}

      _ ->
        {:ok, if(owner.kind == :vk, do: @vk_ttl_s)}
    end
  end

  defp ttl(_, _purpose, _settings, _owner),
    do: bad("expires_after is {anchor: \"created_at\", seconds: 3600 to 2592000}")

  defp ext(name) when is_binary(name) do
    case name |> Path.extname() |> String.trim_leading(".") |> String.downcase() do
      e when byte_size(e) in 1..8 -> if e =~ ~r/\A[a-z0-9]+\z/, do: e, else: "bin"
      _ -> "bin"
    end
  end

  defp ext(_), do: "bin"

  defp filename(n, _purpose) when is_binary(n) and n != "", do: String.slice(n, 0, 255)
  defp filename(_, "batch_output"), do: "batch_output.jsonl"
  defp filename(_, _), do: "upload"

  defp mime(c, _purpose) when is_binary(c) and c != "", do: c
  defp mime(_, p) when p in ["batch", "batch_output"], do: "application/jsonl"
  defp mime(_, _), do: "application/octet-stream"

  @doc "The file `id` of the environment when `owner` may see it."
  @spec get(String.t(), String.t(), owner()) :: {:ok, StoredFile.t()} | {:error, Error.t()}
  def get(env_id, id, owner) do
    with {:ok, _} <- Ket.ID.decode(id, "file"),
         %StoredFile{} = f <- Repo.get_by(StoredFile, id: id, env_id: env_id),
         true <- visible?(f, owner),
         false <- expired?(f) do
      {:ok, f}
    else
      _ -> {:error, Error.new(:not_found, "no such file")}
    end
  end

  defp visible?(f, %{kind: :vk, key_id: k}), do: f.key_id == k
  defp visible?(_f, _owner), do: true

  defp expired?(%{expires_at: nil}), do: false
  defp expired?(%{expires_at: at}), do: DateTime.compare(at, DateTime.utc_now()) != :gt

  @doc "The bytes of a file."
  @spec read(StoredFile.t()) :: {:ok, binary()} | {:error, Error.t()}
  def read(f) do
    case Storage.get(f.storage_key) do
      {:ok, bin} -> {:ok, bin}
      _ -> {:error, Error.new(:not_found, "the file's content is gone")}
    end
  end

  @doc "A file's content as a local path (filesystem storage) or bytes."
  @spec content(StoredFile.t()) ::
          {:ok, {:file, String.t()} | {:data, binary()}} | {:error, Error.t()}
  def content(f) do
    case Storage.local_path(f.storage_key) do
      {:ok, path} ->
        if File.regular?(path),
          do: {:ok, {:file, path}},
          else: {:error, Error.new(:not_found, "the file's content is gone")}

      {:error, _} ->
        with {:ok, bin} <- read(f), do: {:ok, {:data, bin}}
    end
  end

  @doc """
  The page of the environment's files `owner` sees, newest first. `opts`: `purpose`, `limit` (1..10 000, default
  10 000 as OpenAI), `after` (a file id: the files older than it), `order` (`desc` default, `asc`). Returns
  `{files, has_more}`.
  """
  @spec list(String.t(), owner(), keyword()) ::
          {:ok, {[StoredFile.t()], boolean()}} | {:error, Error.t()}
  def list(env_id, owner, opts \\ []) do
    limit = opts[:limit] |> Kernel.||(10_000) |> min(10_000) |> max(1)
    asc = opts[:order] == "asc"
    now = DateTime.utc_now()

    q =
      from(f in StoredFile,
        where: f.env_id == ^env_id and (is_nil(f.expires_at) or f.expires_at > ^now),
        limit: ^(limit + 1)
      )

    q = if asc, do: order_by(q, [f], asc: f.id), else: order_by(q, [f], desc: f.id)
    q = if p = opts[:purpose], do: where(q, [f], f.purpose == ^p), else: q
    q = if owner.kind == :vk, do: where(q, [f], f.key_id == ^owner.key_id), else: q

    with {:ok, q} <- seek(q, opts[:after], asc) do
      rows = Repo.all(q)
      {:ok, {Enum.take(rows, limit), length(rows) > limit}}
    end
  end

  defp seek(q, nil, _asc), do: {:ok, q}

  defp seek(q, id, asc) do
    case Ket.ID.decode(id, "file") do
      {:ok, _} -> {:ok, if(asc, do: where(q, [f], f.id > ^id), else: where(q, [f], f.id < ^id))}
      _ -> bad("after is a file id")
    end
  end

  @doc "The page of the environment's files for the `ai_files.list` Op (`Ket.Repo.Page`, newest first)."
  @spec page(String.t(), String.t() | nil, keyword()) ::
          {:ok, Ket.Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, purpose, opts) do
    q = from(f in StoredFile, where: f.env_id == ^env_id)
    q = if purpose, do: where(q, [f], f.purpose == ^purpose), else: q
    Repo.Page.query(q, [desc: :id], opts[:limit], opts[:after])
  end

  @doc "Deletes a file (row and bytes) when `owner` may see it."
  @spec delete(String.t(), String.t(), owner()) :: {:ok, StoredFile.t()} | {:error, Error.t()}
  def delete(env_id, id, owner) do
    with {:ok, f} <- get(env_id, id, owner),
         :ok <- not_in_use(f) do
      _ = Storage.delete(f.storage_key)
      Repo.delete!(f)
      {:ok, f}
    end
  end

  defp not_in_use(f) do
    if Repo.exists?(
         from(b in Batch, where: b.input_file_id == ^f.id and b.status in ^@active_batch)
       ),
       do:
         {:error, Error.new(:conflict, "the file is the input of a batch that is still running")},
       else: :ok
  end

  @doc "Deletes every expired file (`now`: a `DateTime`, tests). Returns how many it removed."
  @spec prune(keyword()) :: {:ok, non_neg_integer()}
  def prune(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    # shortcut: at most 10 000 files per run; the next daily run takes the rest
    rows =
      Repo.all(
        from(f in StoredFile,
          where:
            not is_nil(f.expires_at) and f.expires_at <= ^now and
              f.id not in subquery(
                from(b in Batch, where: b.status in ^@active_batch, select: b.input_file_id)
              ),
          limit: 10_000
        )
      )

    for f <- rows do
      _ = Storage.delete(f.storage_key)
      Repo.delete!(f)
    end

    {:ok, length(rows)}
  end

  @doc "The OpenAI file object of a row."
  @spec view(StoredFile.t()) :: map()
  def view(f),
    do: %{
      "id" => f.id,
      "object" => "file",
      "bytes" => f.bytes,
      "created_at" => DateTime.to_unix(f.inserted_at),
      "expires_at" => f.expires_at && DateTime.to_unix(f.expires_at),
      "filename" => f.filename,
      "purpose" => f.purpose,
      "status" => "processed",
      "status_details" => nil
    }

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end

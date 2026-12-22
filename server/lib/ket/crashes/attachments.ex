defmodule Ket.Crashes.Attachments do
  @moduledoc """
  Crash attachments in object storage (06 §2.3, §2.8).

  `store/2` is the pipeline step: each spooled file of a crash (`Ket.Crashes.Spool`) is uploaded to `Ket.Storage`
  under `<org>/<prj>/<env>/attachments/<yyyy>/<mm>/<att_id>` (`crash-dumps/` for `event.minidump` items; the month
  of the `att_` id, so a replayed record names the same key), then the spool file is deleted and its bytes go back
  to the spool cap (`Spool.delete/1`, which calls `Spool.release/1`). Each entry of the payload's `attachments`
  gains `key` and `stored`. A spool file already gone on replay was uploaded by the first pass (`stored` when the
  object exists); a failed upload keeps the file for the spool janitor and the entry `stored: false`.

  `link/3` is Op `attachments.get`: a download URL valid 5 minutes (`Ket.Storage.presign_get/3`). `prune/1` is the
  daily retention sweep (`Ket.Crashes.Jobs.PruneAttachments`): objects whose `att_` id is older than 30 days.
  shortcut: retention is the fixed 30-day `attachments` default; per-env policies come with 06 §5.5 retention.
  shortcut: no `object_refs` rows (06 §2.12.1): the DSR object purge reads keys from the payloads until it exists.
  """
  require Logger

  alias Ket.Crashes.Spool
  alias Ket.{Error, Storage, Tenancy}

  @kinds ~w(attachments crash-dumps)
  @ttl_s 300

  @doc "Uploads the spooled `refs` (Ingest's attachment entries with `:path`) of a crash of `env_id`."
  @spec store(String.t(), [map()]) :: [map()]
  def store(_env_id, []), do: []

  def store(env_id, refs) do
    scope = scope(env_id)
    Enum.map(refs, &upload(scope, &1))
  end

  defp upload(scope, ref) do
    entry = Map.delete(ref, :path)

    case scope && key(scope, entry) do
      nil -> Map.merge(entry, %{"key" => nil, "stored" => false})
      key -> Map.merge(entry, %{"key" => key, "stored" => put(key, ref)})
    end
  end

  # the path is the spool ref Ingest wrote (spool dir + a generated att_ id), never request data
  # sobelow_skip ["Traversal.FileModule"]
  defp put(key, %{path: path} = ref) do
    if File.regular?(path) do
      case Storage.put(key, File.stream!(path, 65_536)) do
        {:ok, _} ->
          Spool.delete(%{path: path, size: ref["size"] || 0})
          true

        {:error, reason} ->
          Logger.warning("crash attachment upload failed: #{inspect(reason)}")
          false
      end
    else
      exists?(key)
    end
  rescue
    e ->
      Logger.warning("crash attachment upload failed: #{Exception.message(e)}")
      false
  end

  @doc "The object key of an attachment entry (`id`, `attachment_type`) in `scope`; nil for a malformed id."
  @spec key(map(), map()) :: String.t() | nil
  def key(scope, %{"id" => id} = entry) do
    case id_time(id) do
      {:ok, at} ->
        kind =
          if entry["attachment_type"] == "event.minidump", do: "crash-dumps", else: "attachments"

        Storage.key(scope, kind, id, nil, at)

      :error ->
        nil
    end
  end

  defp id_time(id) do
    case Ket.ID.decode(id, "att") do
      {:ok, <<ms::48, _::80>>} -> {:ok, DateTime.from_unix!(ms, :millisecond)}
      _ -> :error
    end
  end

  defp scope(env_id) do
    with %{project_id: pid} <- Tenancy.get_environment(env_id),
         %{org_id: org} <- Tenancy.get_project(pid) do
      %{org_id: org, project_id: pid, env_id: env_id}
    end
  end

  @doc """
  A download link for attachment `id` of a crash `payload` in `scope` (the Op target): `{:ok, %{id, name,
  content_type, attachment_type, size, url, expires_at}}`, or `not_found` when the crash has no such attachment
  or it is not (or no longer) stored.
  """
  @spec link(map(), map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def link(scope, payload, id) do
    prefix = Enum.join([scope.org_id, scope.project_id, scope.env_id], "/") <> "/"

    with %{"key" => key, "stored" => true} = a when is_binary(key) <- find(payload, id),
         # the key is the pipeline's, never input; checked against the target anyway
         true <- String.starts_with?(key, prefix),
         true <- exists?(key),
         now = System.os_time(:second),
         {:ok, url} <- Storage.presign_get(key, @ttl_s, filename: download_name(a), now: now) do
      {:ok,
       %{
         id: a["id"],
         name: a["name"] || "",
         content_type: a["content_type"] || "",
         attachment_type: a["attachment_type"] || "event.attachment",
         size: a["size"] || 0,
         url: url,
         expires_at: DateTime.from_unix!(now + @ttl_s)
       }}
    else
      _ -> {:error, Error.new(:not_found, "attachment not found or not stored")}
    end
  end

  # a sealed object (06 §5.8 at-rest encryption) exists too: the download route opens it
  defp exists?(key) do
    case Storage.local_path(key) do
      {:ok, _} -> true
      {:error, :sealed} -> true
      _ -> false
    end
  end

  defp find(payload, id) do
    case payload["attachments"] do
      list when is_list(list) -> Enum.find(list, &match?(%{"id" => ^id}, &1))
      _ -> nil
    end
  end

  defp download_name(%{"name" => name, "id" => id}) do
    base = if is_binary(name), do: Path.basename(name), else: ""
    if base in ["", ".", ".."], do: id, else: base
  end

  @doc """
  Deletes stored attachments and crash dumps whose `att_` id is older than `KET_CRASH_ATTACHMENT_RETENTION_DAYS` (default 30) before `now`
  (unix ms, opt `:now`). Returns `{:ok, deleted}`.
  """
  @spec prune(keyword()) :: {:ok, non_neg_integer()}
  def prune(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:millisecond) end)
    cutoff = now - Ket.Config.setting(:crash_attachment_retention_days) * 86_400_000

    n =
      for org <- Tenancy.list_orgs(),
          prj <- Tenancy.list_projects(org.id),
          env <- Tenancy.list_environments(prj.id),
          kind <- @kinds,
          reduce: 0 do
        acc -> acc + prune_prefix(Enum.join([org.id, prj.id, env.id, kind], "/"), cutoff)
      end

    {:ok, n}
  end

  # shortcut: at most 100 000 objects per env, kind and run (oldest months first); the next run takes the rest
  defp prune_prefix(prefix, cutoff) do
    case Storage.list(prefix, limit: 100_000) do
      {:ok, keys} -> Enum.count(keys, &(expired?(&1, cutoff) and Storage.delete(&1) == :ok))
      {:error, _} -> 0
    end
  end

  defp expired?(key, cutoff) do
    case key |> Path.basename() |> id_time() do
      {:ok, at} -> DateTime.to_unix(at, :millisecond) < cutoff
      :error -> false
    end
  end

  @doc "Removes partial objects of interrupted uploads older than an hour (the spool janitor, per node)."
  @spec sweep_partial() :: non_neg_integer()
  def sweep_partial, do: Enum.sum_by(@kinds, &Storage.sweep_partial(&1, 3600))
end

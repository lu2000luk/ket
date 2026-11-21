defmodule Ket.Scripts.Bundles do
  @moduledoc """
  Content-addressed, immutable artifacts of script versions in `Ket.Storage` (03 §9.2 step 6), keyed by the sha256
  of the stored bytes: `script-bundles/<hex>` (the module map workerd loads: `{mainModule, modules,
  compatibilityDate, compatibilityFlags?}` as JSON), `script-sourcemaps/<hex>` and `script-sources/<hex>` (the
  uploaded files and `package.json`, zstd-compressed JSON; as built: JSON rather than the plan's zstd tar, so
  `script_versions.diff` reads it without unpacking).

  `fetch/1` is the bridge's bundle source for deployed versions (`GET /bridge/v1/bundle/<key>`): it reads the
  version's bundle once and caches it in the node's bridge table (`Ket.Scripts.Bridge.put_bundle/2`).
  shortcut: that cache is never evicted; bound it by the loaded-isolate count when installs keep many versions.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Repo
  alias Ket.Scripts.{Bridge, Version}

  @kinds %{bundle: "script-bundles", sourcemap: "script-sourcemaps", source: "script-sources"}

  @doc "Stores `bin` as `kind`; returns its raw 32-byte sha256."
  @spec put(atom(), binary()) :: {:ok, binary()} | {:error, term()}
  def put(kind, bin) do
    sha = :crypto.hash(:sha256, bin)

    with {:ok, _} <- Ket.Storage.put(key(kind, sha), bin), do: {:ok, sha}
  end

  @doc "Reads `kind` by its raw sha256, verifying it."
  @spec get(atom(), binary()) :: {:ok, binary()} | {:error, term()}
  def get(kind, sha) do
    with {:ok, bin} <- Ket.Storage.get(key(kind, sha)) do
      if :crypto.hash(:sha256, bin) == sha, do: {:ok, bin}, else: {:error, :integrity}
    end
  end

  defp key(kind, sha), do: Map.fetch!(@kinds, kind) <> "/" <> Base.encode16(sha, case: :lower)

  @doc "The stored source archive of uploaded `files` (`%{path => text}`) and `package_json` (map or nil)."
  @spec encode_source(map(), map() | nil) :: binary()
  def encode_source(files, package_json) do
    json =
      Jason.encode!(%{
        "files" => files |> Enum.sort() |> Enum.map(&Tuple.to_list/1),
        "package_json" => package_json
      })

    IO.iodata_to_binary(:zstd.compress(json))
  end

  @doc "The source of a version: `{:ok, %{files: %{path => text}, package_json}}`."
  @spec source(Version.t()) :: {:ok, map()} | {:error, term()}
  def source(%Version{source_sha256: nil}), do: {:error, :no_source}

  def source(%Version{source_sha256: sha}) do
    with {:ok, bin} <- get(:source, sha),
         {:ok, %{"files" => files} = m} <-
           Jason.decode(IO.iodata_to_binary(:zstd.decompress(bin))) do
      {:ok, %{files: Map.new(files, fn [p, t] -> {p, t} end), package_json: m["package_json"]}}
    end
  end

  @doc false
  # the bridge source: `scv_<id>:<sha12>[:<env>]` → the version's module map
  @spec fetch(String.t()) :: {:ok, map()} | :error
  def fetch(key) do
    with [scv, sha12 | _] <- String.split(key, ":"),
         {:ok, _} <- Ket.ID.decode(scv, "scv"),
         %Version{bundle_sha256: <<_::binary>> = sha} <-
           Repo.one(from(v in Version, where: v.id == ^scv and v.status != :failed)),
         true <- String.starts_with?(Base.encode16(sha, case: :lower), sha12),
         {:ok, bin} <- get(:bundle, sha),
         {:ok, bundle} <- Jason.decode(bin) do
      Bridge.put_bundle(key, bundle)
      {:ok, bundle}
    else
      _ -> :error
    end
  end
end

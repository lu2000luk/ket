defmodule Ket.Krm.Downloads do
  @moduledoc """
  The KRM binaries this Ket serves at `/krm/v1/download/<os>/<arch>` (26 §11.4), read from `KET_KRM_DIST_DIR` in the
  layout of `deploy/docker/krm-dist.sh`: `<os>-<arch>[-gpu]/krm` (`krm.exe` on Windows) and the release's
  `SHA256SUMS`. A request names one of `platforms/0`, so no path comes from it.

  Checksum and version come from `SHA256SUMS`, so a damaged file fails the installer's check. Without that file the
  binary itself is hashed and the version is nil (a binary the admin built and put there).
  """
  alias Ket.Error
  alias Ket.Krm.{Install, Self}

  @type download :: %{
          os: String.t(),
          arch: String.t(),
          path: String.t(),
          size: non_neg_integer(),
          sha256: String.t(),
          version: String.t() | nil
        }

  @doc "Every `{os, arch}` a release has: `Ket.Krm.Install.platforms/0` and the Linux GPU variants (`x86_64-gpu`)."
  def platforms,
    do:
      Install.platforms() ++
        for({"linux", arch} <- Install.platforms(), do: {"linux", arch <> "-gpu"})

  @doc "Whether a download needs no key (`krm_instance_settings.update`, default true)."
  def public?, do: Self.settings()["public_downloads"]

  @doc "The binaries that are there."
  @spec list() :: [download()]
  def list do
    for {os, arch} <- platforms(), {:ok, d} <- [get(os, arch)], do: d
  end

  @doc "The binary of a platform, or a `not_found` that says how to get one."
  @spec get(String.t(), String.t()) :: {:ok, download()} | {:error, Error.t()}
  # sobelow_skip ["Traversal.FileModule"]
  # os and arch are one of platforms/0, the folder is operator config
  def get(os, arch) do
    path = path(os, arch)

    with nil <- missing(os, arch),
         {:ok, %{size: size}} <- File.stat(path) do
      {version, sha256} = listed(os, arch) || {nil, hash(path)}

      {:ok, %{os: os, arch: arch, path: path, size: size, sha256: sha256, version: version}}
    else
      {:error, _} -> {:error, Error.new(:not_found, absent(os, arch))}
      message -> {:error, Error.new(:not_found, message)}
    end
  end

  @doc "Why this Ket cannot serve the binary of a platform and what to do about it, or nil."
  @spec missing(String.t(), String.t()) :: String.t() | nil
  # sobelow_skip ["Traversal.FileModule"]
  def missing(os, arch) do
    cond do
      {os, arch} not in platforms() ->
        "KRM has no build for this system. There are: " <>
          Enum.map_join(platforms(), ", ", fn {o, a} -> "#{o}/#{a}" end)

      File.regular?(path(os, arch)) ->
        nil

      true ->
        absent(os, arch)
    end
  end

  defp absent(os, arch) do
    v = Ket.Krm.bundled_version()

    "this Ket has no KRM binary for #{os}/#{arch}. Take #{asset(v, os, arch)} from the GitHub release krm-v#{v} of " <>
      "the Ket repository, or let Ket serve it: run an image built with KRM_VERSION=#{v}, or put the file at " <>
      "#{os}-#{arch}/#{bin(os)} in the folder KET_KRM_DIST_DIR names"
  end

  defp asset(v, os, arch), do: "krm-#{v}-#{os}-#{arch}#{Path.extname(bin(os))}"
  defp bin("windows"), do: "krm.exe"
  defp bin(_os), do: "krm"

  defp dir, do: Application.get_env(:ket, :boot, [])[:krm_dist_dir] || "/opt/ket/krm"
  defp path(os, arch), do: Path.join([dir(), "#{os}-#{arch}", bin(os)])

  # `<sha256>  krm-<version>-<os>-<arch>[.exe]`, with ` *` before the name after a binary-mode sha256sum
  # sobelow_skip ["Traversal.FileModule"]
  defp listed(os, arch) do
    with {:ok, sums} <- File.read(Path.join(dir(), "SHA256SUMS")),
         line = ~r/^([0-9a-f]{64}) [ *]krm-(\S+)-#{os}-#{arch}(?:\.exe)?\r?$/m,
         [_, sha256, version] <- Regex.run(line, sums) do
      {version, sha256}
    else
      _ -> nil
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp hash(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end
end

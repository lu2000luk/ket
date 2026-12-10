defmodule Ket.Krm.Install do
  @moduledoc """
  Copyable install commands for a monitor (26 §13.1, `krm_monitors.install_commands`): per platform the download
  from this Ket (`/krm/v1/download/<os>/<arch>`, checked against its `…/sha256`), then `krm service install` with
  the name, endpoint and token; the Docker one-liner (host mounts, `pid`/`network` host, read-only Docker socket);
  Helm values for the DaemonSet with an enrollment key Secret; and the `krm.toml` bootstrap for a manual install.
  Without a minted token the commands carry `<TOKEN>`. KRM never updates itself: the same commands install a newer
  binary.
  """

  @platforms [
    {"linux", "x86_64"},
    {"linux", "aarch64"},
    {"macos", "x86_64"},
    {"macos", "aarch64"},
    {"windows", "x86_64"},
    {"freebsd", "x86_64"},
    {"freebsd", "aarch64"}
  ]

  @doc "The platforms KRM ships for: `{os, arch}`."
  def platforms, do: @platforms

  @doc """
  The commands for `monitor` (a map with `name`): `opts` `endpoint` (the Ket base URL), `token` (nil: `<TOKEN>`),
  `os`, `arch` (filters), `method` (`service`, `docker`, `helm`, `manual`; nil = all) and `image` (the KRM image).
  """
  @spec commands(map(), keyword()) :: [map()]
  def commands(monitor, opts) do
    ctx = %{
      name: monitor.name,
      endpoint: String.trim_trailing(opts[:endpoint], "/"),
      token: opts[:token] || "<TOKEN>",
      image: opts[:image] || image()
    }

    services =
      for {os, arch} <- @platforms,
          opts[:os] in [nil, os],
          opts[:arch] in [nil, arch],
          do: %{method: "service", os: os, arch: arch, command: service(os, arch, ctx)}

    other = [
      %{method: "docker", os: "linux", arch: nil, command: docker(ctx)},
      %{method: "helm", os: nil, arch: nil, command: helm(ctx)},
      %{method: "manual", os: nil, arch: nil, command: toml(ctx)}
    ]

    Enum.filter(services ++ other, &(opts[:method] in [nil, &1.method]))
  end

  # shortcut: the published image name is set with #550's release workflow; until then `config :ket, Ket.Krm, image:`
  defp image,
    do:
      "#{Application.get_env(:ket, Ket.Krm, [])[:image] || "ket-krm"}:#{Ket.Krm.bundled_version()}"

  defp url(ctx, os, arch), do: "#{ctx.endpoint}/krm/v1/download/#{os}/#{arch}"

  defp service("windows", arch, ctx) do
    """
    $krm = "$env:ProgramFiles\\krm\\krm.exe"
    New-Item -ItemType Directory -Force (Split-Path $krm) | Out-Null
    Invoke-WebRequest #{url(ctx, "windows", arch)} -OutFile $krm
    if ((Get-FileHash $krm -Algorithm SHA256).Hash -ne (Invoke-RestMethod #{url(ctx, "windows", arch)}/sha256).Trim()) { throw "checksum mismatch" }
    & $krm service install --name #{ctx.name} --endpoint #{ctx.endpoint} --token #{ctx.token} --start
    """
  end

  defp service(os, arch, ctx) do
    check =
      case os do
        "linux" -> "sha256sum -c -"
        "macos" -> "shasum -a 256 -c -"
        "freebsd" -> "sha256 -c -"
      end

    fetch = if os == "freebsd", do: "fetch -qo", else: "curl -fsSL -o"
    sum = if os == "freebsd", do: "fetch -qo -", else: "curl -fsSL"

    """
    #{fetch} /tmp/krm #{url(ctx, os, arch)} \\
      && echo "$(#{sum} #{url(ctx, os, arch)}/sha256)  /tmp/krm" | #{check} \\
      && sudo install -m 0755 /tmp/krm /usr/local/bin/krm \\
      && echo "#{ctx.token}" | sudo krm service install --name #{ctx.name} --endpoint #{ctx.endpoint} --token-file /dev/stdin --start
    """
  end

  defp docker(ctx) do
    """
    docker run -d --name ket-krm --restart unless-stopped --pid host --network host \\
      -v /:/host:ro -v /var/run/docker.sock:/var/run/docker.sock:ro \\
      -e KRM_NAME=#{ctx.name} -e KRM_ENDPOINT=#{ctx.endpoint} -e KRM_TOKEN=#{ctx.token} -e KRM_HOST_ROOT=/host \\
      #{ctx.image}
    """
  end

  defp helm(ctx) do
    """
    kubectl create secret generic ket-krm-enroll --from-literal=key=<ENROLLMENT_KEY>
    helm upgrade --install ket ket/ket --reuse-values \\
      --set krm.daemonset.enabled=true \\
      --set krm.daemonset.endpoint=#{ctx.endpoint} \\
      --set krm.daemonset.enrollmentKeySecret=ket-krm-enroll
    """
  end

  defp toml(ctx) do
    """
    name = "#{ctx.name}"
    endpoint = "#{ctx.endpoint}"
    token = "#{ctx.token}"
    """
  end
end

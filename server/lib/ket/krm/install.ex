defmodule Ket.Krm.Install do
  @moduledoc """
  Copyable install commands for a monitor (26 §13.1, `krm_monitors.install_commands`): per platform the download
  from this Ket (`/krm/v1/download/<os>/<arch>`, checked against its `…/sha256`), then `krm service install` with
  the name, endpoint and token; the Docker one-liner (host mounts, `pid`/`network` host, read-only Docker socket);
  Helm values for the DaemonSet with an enrollment key Secret; and the `krm.toml` bootstrap for a manual install.
  Without a minted token the commands carry `<TOKEN>`. KRM never updates itself: the same commands install a newer
  binary.
  """
  alias Ket.Krm.Downloads

  @helm_note "Run it in the folder of the Ket repository the chart was installed from; ket is the release and namespace. " <>
               "The key is an enrollment key"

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
  `os`, `arch` (filters), `method` (`service`, `docker`, `helm`, `manual`; nil = all). `note` says what the command
  still needs (nil: nothing). With `public_downloads` off the service commands send the token with the download.
  """
  @spec commands(map(), keyword()) :: [map()]
  def commands(monitor, opts) do
    ctx = %{
      name: monitor.name,
      endpoint: String.trim_trailing(opts[:endpoint], "/"),
      token: opts[:token] || "<TOKEN>",
      image: Application.get_env(:ket, :boot, [])[:krm_image],
      key?: not Downloads.public?()
    }

    services =
      for {os, arch} <- @platforms,
          opts[:os] in [nil, os],
          opts[:arch] in [nil, arch],
          do: %{
            method: "service",
            os: os,
            arch: arch,
            command: service(os, arch, ctx),
            note: Downloads.missing(os, arch)
          }

    other = [
      %{method: "docker", os: "linux", arch: nil, command: docker(ctx), note: docker_note(ctx)},
      %{method: "helm", os: nil, arch: nil, command: helm(ctx), note: @helm_note},
      %{method: "manual", os: nil, arch: nil, command: toml(ctx), note: nil}
    ]

    Enum.filter(services ++ other, &(opts[:method] in [nil, &1.method]))
  end

  # the published image of krm.yml is ghcr.io/<owner>/ket-krm; Ket's own image is built with its name in KET_KRM_IMAGE
  defp image(%{image: nil}), do: "ghcr.io/<owner>/ket-krm:#{Ket.Krm.bundled_version()}"

  defp image(%{image: image}) do
    if image |> Path.basename() |> String.contains?([":", "@"]),
      do: image,
      else: "#{image}:#{Ket.Krm.bundled_version()}"
  end

  defp docker_note(%{image: nil}),
    do:
      "Replace <owner> with the GitHub owner that publishes your images, or set KET_KRM_IMAGE to the image and restart Ket"

  defp docker_note(_ctx), do: nil

  defp url(ctx, os, arch), do: "#{ctx.endpoint}/krm/v1/download/#{os}/#{arch}"

  defp service("windows", arch, ctx) do
    auth = if ctx.key?, do: " -Headers @{ Authorization = 'Bearer #{ctx.token}' }", else: ""

    """
    $krm = "$env:ProgramFiles\\krm\\krm.exe"
    New-Item -ItemType Directory -Force (Split-Path $krm) | Out-Null
    Invoke-WebRequest -UseBasicParsing #{url(ctx, "windows", arch)}#{auth} -OutFile $krm
    if ((Get-FileHash $krm -Algorithm SHA256).Hash -ne (Invoke-RestMethod #{url(ctx, "windows", arch)}/sha256#{auth}).Trim()) { throw "checksum mismatch" }
    & $krm service install --name #{ctx.name} --endpoint #{ctx.endpoint} --token #{ctx.token} --start
    """
  end

  # fetch and sha256 are in the base system, sudo is not: run it as root
  defp service("freebsd", arch, ctx) do
    url = url(ctx, "freebsd", arch)
    fetch = if ctx.key?, do: ~s(HTTP_AUTH="basic:*:krm:#{ctx.token}" fetch), else: "fetch"

    """
    #{fetch} -qo /tmp/krm #{url} \\
      && sha256 -c "$(#{fetch} -qo - #{url}/sha256)" /tmp/krm \\
      && install -m 0755 /tmp/krm /usr/local/bin/krm \\
      && echo "#{ctx.token}" | krm service install --name #{ctx.name} --endpoint #{ctx.endpoint} --token-file /dev/stdin --start
    """
  end

  defp service(os, arch, ctx) do
    url = url(ctx, os, arch)
    check = if os == "macos", do: "shasum -a 256 -c -", else: "sha256sum -c -"

    # the key goes through stdin: a process list shows arguments
    curl =
      if ctx.key?,
        do: ~s(echo "Authorization: Bearer #{ctx.token}" | curl -fsSL -H @-),
        else: "curl -fsSL"

    """
    #{curl} -o /tmp/krm #{url} \\
      && echo "$(#{curl} #{url}/sha256)  /tmp/krm" | #{check} \\
      && sudo mkdir -p /usr/local/bin && sudo install -m 0755 /tmp/krm /usr/local/bin/krm \\
      && echo "#{ctx.token}" | sudo /usr/local/bin/krm service install --name #{ctx.name} --endpoint #{ctx.endpoint} --token-file /dev/stdin --start
    """
  end

  defp docker(ctx) do
    """
    docker run -d --name ket-krm --restart unless-stopped --pid host --network host \\
      -v /:/host:ro -v /var/run/docker.sock:/var/run/docker.sock:ro -v ket-krm:/var/lib/krm \\
      -e KRM_NAME=#{ctx.name} -e KRM_ENDPOINT=#{ctx.endpoint} -e KRM_TOKEN=#{ctx.token} -e KRM_HOST_ROOT=/host \\
      #{image(ctx)}
    """
  end

  # the chart takes the image next to Ket's own (`<image.repository>-krm`)
  defp helm(ctx) do
    """
    kubectl -n ket create secret generic ket-krm-enroll --from-literal=key=<ENROLLMENT_KEY>
    helm upgrade ket deploy/helm/ket -n ket --reuse-values \\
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

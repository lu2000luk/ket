# Install KRM

## 1. Create the monitor

Open **Nodes → Add node**, or call the API. The key needs `monitors:admin`:

```sh
curl -X POST "$KET_URL/api/v1/environments/$ENV_ID/krm-monitors" \
  -H "Authorization: Bearer $KET_KEY" -H "Content-Type: application/json" \
  -d '{"name": "web-1", "labels": {"role": "web"}}'
```

The answer holds a token, `ket_krm_…`, shown once. It belongs to this one monitor: use another monitor, or an
[enrollment key](#many-machines), for the next machine. A name has lowercase letters, digits, dots, dashes and
underscores, up to 63.

## 2. Get the binary

**Nodes → Add node** shows a command per system that downloads the binary from your Ket, checks it and installs the
service. Ket serves the binaries its image was built with:

```sh
curl -fsSL -o krm "$KET_URL/krm/v1/download/linux/x86_64"
echo "$(curl -fsSL "$KET_URL/krm/v1/download/linux/x86_64/sha256")  krm" | sha256sum -c -
```

- [`krm_downloads.list`](../../reference/api/monitors/krm_downloads.list.md) lists what is there: `linux`, `macos`,
  `windows` and `freebsd` with `x86_64` or `aarch64`, and `linux/x86_64-gpu` and `linux/aarch64-gpu`.
- An answer of 404 says the image was built without KRM. Put the files of a release into a folder as
  `<os>-<arch>/krm` (`krm.exe` on Windows) with its `SHA256SUMS`, and name the folder in
  [`KET_KRM_DIST_DIR`](../../reference/env-vars.md#ket_krm_dist_dir).
- Downloads need no key. With **Public downloads** off in the instance settings under Nodes they take a monitor token or
  an enrollment key (`Authorization: Bearer ket_krm_…`), and the shown commands send it.
- One address can take 60 binaries an hour
  ([`KET_KRM_DOWNLOADS_PER_HOUR`](../../reference/env-vars.md#ket_krm_downloads_per_hour)).

### From a release

Each KRM version is a GitHub release `krm-v<version>` of the Ket repository with one file per system and a
`SHA256SUMS`:

| System | File |
|---|---|
| Linux x86-64, any distribution | `krm-<version>-linux-x86_64` |
| Linux ARM64 | `krm-<version>-linux-aarch64` |
| Linux with an NVIDIA GPU (glibc 2.28 or newer) | the same names ending in `-gpu` |
| macOS Intel, Apple silicon | `krm-<version>-macos-x86_64`, `krm-<version>-macos-aarch64` |
| Windows x86-64 | `krm-<version>-windows-x86_64.exe` |
| FreeBSD | `krm-<version>-freebsd-x86_64`, `krm-<version>-freebsd-aarch64` |

Check the file before you run it:

```sh
sha256sum --ignore-missing -c SHA256SUMS
```

A machine without internet access can take the binary from the Ket image instead, when that image was built with KRM:

```sh
docker compose cp ket:/opt/ket/krm/linux-x86_64/krm ./krm
```

## 3. Install the service

`krm service install` writes the config, stores the token where only the service can read it, and registers the
service. Add `--print` to see every step without changing anything.

### Linux

```sh
sudo install -m 0755 krm-*-linux-x86_64 /usr/local/bin/krm
sudo krm service install --name web-1 --endpoint https://ket.example.com --token-file - --start
```

Paste the token and press Ctrl+D: it stays out of the shell history and the process list. systemd and OpenRC are
detected (`--init` picks one).

The service runs as the user `krm`, which it creates. Reading Docker or the journal needs a group; other users' process
details need a capability:

```sh
sudo krm service install --name web-1 --endpoint https://ket.example.com --token-file - \
  --group docker --group systemd-journal --cap CAP_SYS_PTRACE --start
```

Membership of `docker` is close to root on that machine. [Permissions](collectors.md#permissions) lists what each
collector needs.

### macOS

```sh
sudo install -m 0755 krm-*-macos-aarch64 /usr/local/bin/krm
sudo krm service install --name mac-1 --endpoint https://ket.example.com --token-file - --start
```

It runs as a launchd daemon, as root. The binaries are not notarized: a file downloaded with a browser needs
`xattr -d com.apple.quarantine /usr/local/bin/krm` first.

### Windows

In a terminal opened as Administrator:

```powershell
New-Item -ItemType Directory -Force "$env:ProgramFiles\krm" | Out-Null
Copy-Item .\krm-*-windows-x86_64.exe "$env:ProgramFiles\krm\krm.exe"
& "$env:ProgramFiles\krm\krm.exe" service install --name win-1 --endpoint https://ket.example.com --token-file token.txt --start
Remove-Item token.txt
```

The service runs as the virtual account `NT SERVICE\krm`.

### FreeBSD

```sh
install -m 0755 krm-*-freebsd-x86_64 /usr/local/bin/krm
krm service install --name bsd-1 --endpoint https://ket.example.com --token-file - --start
```

### Docker

```sh
docker run -d --name ket-krm --restart unless-stopped --pid host --network host \
  -v /:/host:ro -v /var/run/docker.sock:/var/run/docker.sock:ro -v ket-krm:/var/lib/krm \
  -e KRM_HOST_ROOT=/host -e KRM_NAME=web-1 -e KRM_ENDPOINT=https://ket.example.com -e KRM_TOKEN \
  ghcr.io/<owner>/ket-krm:<version>
```

[`KET_KRM_IMAGE`](../../reference/env-vars.md#ket_krm_image) sets the image the dashboard shows here. Images built by the
release workflow have it set. `-e KRM_TOKEN` without a value takes it from your shell. The mounts let the agent see the host instead of its own
container, and the volume keeps the offline buffer across updates. Leave out the socket mount to skip container
metrics: whoever controls a process with that socket controls the machine, even when it is mounted read-only.

Without `-v /:/host:ro`, `KRM_HOST_ROOT` and `--pid host` the agent measures its container only.

### Kubernetes

The Helm chart runs one agent per node. Create an [enrollment key](#many-machines), put it in a Secret, and switch the
DaemonSet on:

```sh
kubectl -n ket create secret generic ket-krm-enroll --from-literal=key=<enrollment key>
helm upgrade ket deploy/helm/ket -n ket --reuse-values \
  --set krm.daemonset.enabled=true \
  --set krm.daemonset.enrollmentKeySecret=ket-krm-enroll
```

| Value under `krm.daemonset` | Default |
|---|---|
| `enabled` | `false` |
| `enrollmentKeySecret`, `enrollmentKeySecretKey` | none (required), `key` |
| `endpoint` | the chart's `publicUrl` |
| `image.repository`, `image.tag` | `<image.repository>-krm`, the chart's app version |
| `tolerations` | every taint, so control plane nodes report too |
| `resources`, `nodeSelector`, `priorityClassName`, `podAnnotations`, `env` | see the chart |

Each node becomes a monitor named after it and keeps its own token in `/var/lib/krm` on the node.

### Without a service

Any supervisor can run `krm run` with a [`krm.toml`](configuration.md#krmtoml) or `KRM_` variables. `krm test` runs the
collectors once and prints what they would send; it contacts nobody.

## 4. Check it

The node turns **Online** within a few seconds. On the machine:

```sh
krm service status
krm config print --effective
```

## Many machines

An enrollment key lets machines create their own monitor on first contact. Create one under **Nodes → Enrollment keys**
(or [`krm_enrollment.create`](../../reference/api/monitors/krm_enrollment.create.md); a person has to do it, not a
key), and use it in place of the token:

```sh
sudo krm service install --name "$(hostname -s)" --endpoint https://ket.example.com --enroll ket_krm_… --start
```

The first contact swaps it for a token of that monitor alone, so the key is not used again on that machine. Limit the
key with a name pattern (`web-*`), a number of uses, an expiry and IP ranges, and give it the
[profiles](configuration.md#profiles-and-overrides) and labels new nodes start with. Revoking the key leaves enrolled
nodes working.

## Files

| | Program | Config | State: token and offline buffer |
|---|---|---|---|
| Linux | `/usr/local/bin/krm` | `/etc/krm/krm.toml` | `/var/lib/krm` |
| FreeBSD | `/usr/local/bin/krm` | `/usr/local/etc/krm/krm.toml` | `/var/db/krm` |
| macOS | `/usr/local/bin/krm` | `/Library/Application Support/krm/krm.toml` | `/Library/Application Support/krm` |
| Windows | `%ProgramFiles%\krm\krm.exe` | `%ProgramData%\krm\krm.toml` | `%ProgramData%\krm` |

## Upgrade

KRM never updates itself. The Nodes page marks agents older than the version your Ket ships with. Install the new
binary and restart; config, token and buffer stay:

```sh
sudo install -m 0755 krm-*-linux-x86_64 /usr/local/bin/krm
sudo krm service restart
```

On Windows stop the service before you replace `krm.exe`. With Docker, remove the container and run the new tag with
the same volume. Update Ket first, then the agents.

## Uninstall

```sh
sudo krm service uninstall          # keeps config, token and buffered data
sudo krm service uninstall --purge  # deletes them too; asks first
```

Then delete the monitor in Ket, or disable it to keep its settings. Its stored metrics stay until their retention
ends.

# Checks of scripts/dev-win before it starts anything (sourced: uses its $web_port, $port, $name, $root, $ch and
# running()). Every problem is listed at once with the command that fixes it, so one run is enough to know them all.
#   KET_DEV_MIN_DISK_GIB    free disk space wanted (default 10 for the first build, 2 afterwards; 0: no check)
#   KET_DEV_MIN_MEMORY_GIB  memory of Docker below which a warning is printed (default 4; 0: no check)
problems=0
problem() {
  problems=$((problems + 1))
  printf '✖ %s\n  Fix: %s\n' "$1" "$2" >&2
}
note() { printf '⚠ %s\n' "$1" >&2; }
has() { command -v "$1" >/dev/null 2>&1; }
# GiB with one decimal, from bytes
gib() { awk -v b="$1" 'BEGIN { printf "%.1f", b / 1073741824 }'; }
below() { awk -v b="$1" -v g="$2" 'BEGIN { exit !(b < g * 1073741824) }'; }

check_docker() {
  if ! has docker; then
    problem "docker is not installed or not on PATH" \
      "winget install -e --id Docker.DockerDesktop, start it once, then open a new terminal"
    return
  fi
  if ! info=$(docker info -f '{{.OSType}} {{.MemTotal}}' 2>/dev/null); then
    problem "Docker does not answer: $(docker info 2>&1 >/dev/null | tail -n 1)" "docker desktop start   (wait until it is ready)"
    return
  fi
  docker_ok=1
  if [ "${info%% *}" = windows ]; then
    problem "Docker runs Windows containers, the dev image is a Linux one" \
      "& \"\$Env:ProgramFiles\\Docker\\Docker\\DockerCli.exe\" -SwitchLinuxEngine   (in PowerShell)"
  fi
  mem=${info##* }
  want=${KET_DEV_MIN_MEMORY_GIB:-4}
  if [ "${mem:-0}" -gt 0 ] 2>/dev/null && below "$mem" "$want"; then
    note "Docker has $(gib "$mem") GiB of memory; compiling Ket next to Postgres and ClickHouse wants $want. Raise memory= under [wsl2] in %UserProfile%\\.wslconfig, then run wsl --shutdown and start Docker Desktop."
  fi
}

check_tools() {
  for t in node pnpm npm; do
    has $t || problem "$t is not on PATH" "mise install, then run it through mise: mise x -- just dev-win"
  done
  for t in curl awk sha256sum git; do
    has $t || problem "$t is not on PATH" "run this in Git Bash (winget install -e --id Git.Git)"
  done
  if [ ! -e apps/web/node_modules/vite ]; then
    # in a worktree .git is a file: its node_modules come from the main checkout
    if [ -f .git ]; then
      main=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
      problem "the JS packages are not linked in this worktree" "node ${main%/.git}/scripts/wt-link.mjs"
    else
      problem "the JS packages are not installed" "mise x -- pnpm i"
    fi
  fi
}

# free | used | reserved: listening on it for a moment asks exactly what Vite and Docker will ask
port_state() {
  node -e '
    const net = require("node:net");
    const s = net.createServer();
    s.on("error", (e) => console.log(e.code === "EACCES" ? "reserved" : "used"));
    s.listen(Number(process.argv[1]), "127.0.0.1", () => s.close(() => console.log("free")));
  ' "$1" 2>/dev/null
}

# $1 port, $2 what it is for, $3 the setting that moves it (empty: it cannot move)
check_port() {
  move=""
  [ -n "$3" ] && move=", or use another one: $3=$(($1 + 1)) just dev-win"
  case "$(port_state "$1")" in
    used)
      by=""
      [ -n "$docker_ok" ] && by=$(docker ps --filter "publish=$1" --format '{{.Names}}' 2>/dev/null | head -n 1)
      if [ -n "$by" ]; then
        problem "port $1 ($2) is in use by the container $by" "docker stop $by$move"
      else
        problem "port $1 ($2) is in use by another program" "netstat -ano | findstr :$1 shows its process id, then taskkill //PID <id> //F$move"
      fi ;;
    reserved)
      problem "Windows reserves port $1 ($2)" \
        "netsh interface ipv4 show excludedportrange protocol=tcp lists the reserved ports; as administrator: net stop winnat && net start winnat$move" ;;
  esac
}

check_ports() {
  for p in "$web_port" "$port"; do
    case "$p" in
      '' | *[!0-9]*)
        problem "'$p' is no port number" "set KET_DEV_WEB_PORT and KET_DEV_PORT to numbers from 1024 to 65535"
        return ;;
    esac
  done
  if [ "$web_port" = "$port" ]; then
    problem "the dashboard and the server want the same port $port" "KET_DEV_WEB_PORT=5180 KET_DEV_PORT=18090 just dev-win"
    return
  fi
  has node || return 0
  check_port "$web_port" "the dashboard" KET_DEV_WEB_PORT
  if [ -n "$docker_ok" ] && running; then :; else check_port "$port" "the server" KET_DEV_PORT; fi
  # the databases of dev-deps.yml: whatever container publishes the port is taken for them
  [ -n "$docker_ok" ] || return 0
  for p in 15432 18123; do
    [ -n "$(docker ps --filter "publish=$p" --format '{{.Names}}' 2>/dev/null)" ] ||
      check_port $p "the dev database" ""
  done
}

check_disk() {
  first=10
  [ -n "$docker_ok" ] && docker volume inspect ket-build-ket >/dev/null 2>&1 && first=2
  want=${KET_DEV_MIN_DISK_GIB:-$first}
  free=$(df -Pk . 2>/dev/null | awk 'NR == 2 { printf "%.0f", $4 * 1024 }')
  if [ -n "$free" ] && below "$free" "$want"; then
    problem "$(gib "$free") GiB free on this disk, the dev setup wants $want" \
      "docker system df shows what Docker holds, docker builder prune removes old build layers; KET_DEV_MIN_DISK_GIB=0 goes on anyway"
  fi
}

check_other() {
  [ -n "$docker_ok" ] || return 0
  running || return 0
  other=$(docker inspect -f '{{index .Config.Labels "ket.dev-root"}}' $name 2>/dev/null)
  if [ -n "$other" ] && [ "$other" != "$root" ]; then
    problem "the dev server of another checkout is running" "scripts/dev-win stop"
  fi
}

check() {
  docker_ok=
  case "$(uname -s)" in
    MINGW* | MSYS* | CYGWIN*) ;;
    *) note "dev-win is made for Windows (Git Bash); on Linux and macOS use: mise x -- just dev" ;;
  esac
  check_docker
  check_tools
  check_ports
  check_disk
  check_other
  [ "$problems" -eq 0 ] || { echo "$problems to fix first; nothing was started" >&2; return 1; }
}

# --- when a step fails ---------------------------------------------------------------------------------------------

# the likely cause in a log, with its fix; $1 the log, $2 what failed
diagnose() {
  tail -n "${3:-20}" "$1" >&2
  if grep -Eqi 'nxdomain|no such host|could not resolve|timed? ?out|ENOTFOUND|ECONNRESET|network is unreachable' "$1"; then
    problem "$2: this PC could not reach the internet" "check the connection, VPN and proxy, then run it again: what was downloaded is kept"
  elif grep -Eqi 'no space left|ENOSPC' "$1"; then
    problem "$2: the disk is full" "docker system df, then docker builder prune; run it again afterwards"
  elif grep -Eqi 'port is already allocated|address already in use|ports are not available' "$1"; then
    problem "$2: a port was taken in the meantime" "scripts/dev-win check names it"
  elif grep -Eqi 'out of memory|cannot allocate memory|^Killed' "$1"; then
    problem "$2: Docker ran out of memory" "raise memory= under [wsl2] in %UserProfile%\\.wslconfig, then wsl --shutdown"
  elif grep -Eqi 'econnrefused|connection refused|database system is' "$1"; then
    problem "$2: a dev database did not answer" "docker compose -f deploy/compose/dev-deps.yml up -d --wait"
  elif grep -Eqi 'compilation error|could not compile' "$1"; then
    problem "$2: the code does not compile" "correct the error above and run it again"
  else
    problem "$2" "read $1; scripts/dev-win reset starts over with empty data"
  fi
}

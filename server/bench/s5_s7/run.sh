#!/usr/bin/env sh
# S5-S7: server/bench/s5_s7/run.sh check | s5 | s6 | s7 [--n N] [--conc C] [--memory-mib M]   (docs/spikes/S5-S7.md)
# Needs Docker with cgroup v2. Fetches the pinned workerd into the ket-workerd volume on first use.
cd "$(dirname "$0")/../../.." || exit 1
V=1.20261120.1
MSYS_NO_PATHCONV=1 docker run --rm -v ket-workerd:/w ket-dev:3 sh -c \
  "test -x /w/bin/workerd || (cd /w && curl -sSfL https://registry.npmjs.org/@cloudflare/workerd-linux-64/-/workerd-linux-64-$V.tgz | tar xz --strip-components=1 package/bin/workerd)" || exit 1
DMIX_DOCKER_ARGS="--cpus 4 --memory 8g ${KET_S57_DOCKER_ARGS:---cgroupns=private --cap-add SYS_ADMIN} -v ket-workerd:/opt/workerd:ro" exec scripts/dmix run --no-start bench/s5_s7/run.exs "$@"

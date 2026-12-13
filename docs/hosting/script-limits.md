<!-- ket: aliases=guides/self-hosting/script-limits.md -->
# Script resource limits

## workerd

The image runs as the non-root user `ket`, which cannot create cgroups, so it defaults to `KET_WORKERD_MODE=nocgroup`. In that mode workerd processes run without memory, CPU or pids limits. The watchdog still kills runaways.

To enforce limits, set `KET_WORKERD_MODE=process` and do one of the following:

- run the container as root with a private cgroup namespace and `SYS_ADMIN`:

  ```sh
  docker run --user root --cgroupns=private --cap-add SYS_ADMIN ...
  ```

- or give the container a delegated cgroup v2 subtree.

If delegation fails, Ket logs a warning and runs without limits.

## Crash symbolizer

The crash symbolizer sidecar (`ket-symbolizer`, started on `jobs` nodes) follows the same rule with `KET_SYMBOLIZER_MODE`:

- The image default is `nocgroup`.
- `process` applies `KET_SYMBOLIZER_MEMORY_MAX` (default 1.5 GiB) and one CPU per `KET_SYMBOLIZER_THREADS`.

The symbolizer never uses the network: the server hands it local files only.

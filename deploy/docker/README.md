Multi-stage Dockerfile (builds the Rust NIF) and entrypoint for `ghcr.io/<org>/ket`; filled by roadmap #8 and #10.

`docs.Dockerfile` builds `ghcr.io/<org>/ket-docs`, the docs site (docs/plan/30-docs-site.md §12.3): the `docker`
target of `apps/docs` served by `react-router-serve` on port 3000, non-root, read-only root filesystem, health at
`/docs/_health`. Its context rules are `docs.Dockerfile.dockerignore` (keeps `docs/plan`, which the docs link into).
Both images are built and pushed only by the manual `ci` workflow (jobs `image` and `docs-image`); CI checks the
same layout without Docker (`pnpm --filter @ket/docs check:serve`).

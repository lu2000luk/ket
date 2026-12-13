# ghcr.io/<org>/ket-docs: the docs site (docs/plan/30-docs-site.md §12.3), the `docker` target of apps/docs served by
# react-router-serve. Build from the repo root: docker build -f deploy/docker/docs.Dockerfile .
# Built and pushed only by the manual `ci` workflow (job docs-image, R-25), never in PR CI. Toolchain pins match mise.toml.
# Uses docs.Dockerfile.dockerignore (BuildKit), which keeps docs/plan: the docs link into it.

FROM node:24.22.3-bookworm-slim AS build
# the release line this image serves (`x.y`); the build has no git, so it is the checkout's only version
ARG DOCS_VERSION=""
# repo links outside docs/ and edit links need these (CI passes the repository URL and the commit)
ARG DOCS_REPO_URL=""
ARG DOCS_REF=""
ENV DOCS_TARGET=docker DOCS_BASE=/docs DOCS_VERSIONS=checkout DOCS_VERSION=$DOCS_VERSION CI=true \
    DOCS_REPO_URL=$DOCS_REPO_URL DOCS_REF=$DOCS_REF
RUN npm install -g pnpm@10.34.9
WORKDIR /src
COPY . .
RUN pnpm install --frozen-lockfile --filter @ket/docs... \
 && pnpm --filter @ket/docs build \
 && pnpm --filter @ket/docs deploy --prod --legacy /out \
 && cp -r apps/docs/build apps/docs/.data /out/ \
 && test -f /out/.data/latest/site.json && test -f /out/build/server/index.js

FROM node:24.22.3-bookworm-slim
ARG DOCS_REPO_URL=""
# the shell's repository link reads it at request time
ENV DOCS_REPO_URL=$DOCS_REPO_URL
ENV NODE_ENV=production PORT=3000 HOST=0.0.0.0 DOCS_BASE=/docs DOCS_TARGET=docker DOCS_PUBLIC=false
WORKDIR /app
COPY --from=build --chown=root:root /out /app
# non-root (the image's `node` user, uid 1000); nothing is written at runtime, so the root filesystem can be
# read-only (`docker run --read-only --tmpfs /tmp`)
USER node
EXPOSE 3000
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --retries=3 \
  CMD ["node", "-e", "fetch(`http://127.0.0.1:${process.env.PORT}${process.env.DOCS_BASE}/_health`).then(r => process.exit(r.ok ? 0 : 1), () => process.exit(1))"]
CMD ["node", "node_modules/@react-router/serve/dist/cli.js", "build/server/index.js"]

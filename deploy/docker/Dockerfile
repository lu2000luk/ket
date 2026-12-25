# ghcr.io/<org>/ket: OTP release (01 §3.3, §10.1). Build from the repo root: docker build -f deploy/docker/Dockerfile .
# Build toolchain pins match mise.toml / scripts/dev.Dockerfile.

# the UI Kit library allow-list (19 §5): npm ci from the committed lock without install scripts, ESM entry wrappers
# and lock.json with every file's sha256 (Ket.UiKit.Vendor checks it), copied to /opt/ket/ui-vendor below
FROM node:24.22.3-trixie-slim AS ui-vendor
WORKDIR /opt/ket/ui-vendor
COPY deploy/docker/ui-vendor/package.json deploy/docker/ui-vendor/package-lock.json deploy/docker/ui-vendor/build.mjs ./
RUN npm ci --ignore-scripts --no-audit --no-fund && node build.mjs

FROM hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261104 AS build
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH MIX_ENV=prod
# Rust is for ecto_libsql and the rustler NIFs in server/native (ket_wire, ket_native), built by `mix release`.
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* && mix local.hex --force && mix local.rebar --force \
 && curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.100.0
WORKDIR /src/server
COPY server/mix.exs server/mix.lock ./
COPY server/config config
RUN mix deps.get --only prod && mix deps.compile
COPY server/lib lib
COPY server/priv priv
# the bundled docs for /docs, /llms.txt and the docs MCP (R-4, 07 §7); docs/plan is in .dockerignore
COPY docs priv/docs
# the docs site's reference data (30 §5.2, 7 MB of JSON) is read by apps/docs only, never by Ket.Docs
RUN rm -rf priv/docs/reference/data
# the ket_funnel Doris UDAF jar (11 §7.6) into priv/doris/udf, with Debian's JDK 21 (this stage only)
COPY native/doris-udf /src/native/doris-udf
RUN apt-get update && apt-get install -y --no-install-recommends openjdk-21-jdk-headless \
 && rm -rf /var/lib/apt/lists/* && KET_UDF_JAR=/src/server/priv/doris/udf/ket-udf.jar sh /src/native/doris-udf/build.sh
COPY server/native native
# bin/ket-entry (11 §9.2), the entrypoint below
COPY server/rel rel
# workerd config template and host worker are compiled into Ket.Scripts.Runtime.Proc
COPY runtime/capnp /src/runtime/capnp
COPY runtime/host /src/runtime/host
# the script-types .d.ts the build pipeline type-checks against (03 §9.2 step 4) is compiled into Ket.Scripts.Build
COPY packages/script-types /src/packages/script-types
# the custom AI provider script templates (04 §4.4, #84) are compiled into Ket.AI.Templates
COPY templates/ai-providers /src/templates/ai-providers
RUN mix release --path /out && ls /out/lib/ket-*/priv/docs/guides/*.md > /dev/null && chmod 755 /out/bin/ket-entry
# ket-symbolizer, the crash symbolication sidecar of jobs nodes (06 §2.5), from its pinned Cargo.lock
COPY native/symbolizer /src/native/symbolizer
RUN cd /src/native/symbolizer && cargo build --release --locked && cp target/release/ket-symbolizer /usr/local/bin/ket-symbolizer
# workerd for the scripts runtime (03 §3), pinned with the tarball's sha256 (03 §16 supply chain)
ARG TARGETARCH
RUN case "$TARGETARCH" in       amd64|"") a=64; sum=ea2c2fa9849666d460a572f02d21b3e057a0ebaba23af49386e9b4dee5ef7faf ;;       arm64) a=arm64; sum=2680e5abc2498bb8e44506666d870c97aa6585c7f7e39bb5dbcf5b0b6857f35f ;;       *) echo "unsupported TARGETARCH $TARGETARCH" >&2; exit 1 ;;     esac  && curl -sSfL --retry 5 --retry-all-errors --retry-delay 5 -o /tmp/wd.tgz "https://registry.npmjs.org/@cloudflare/workerd-linux-$a/-/workerd-linux-$a-1.20261120.1.tgz"  && echo "$sum  /tmp/wd.tgz" | sha256sum -c -  && tar xzf /tmp/wd.tgz -C /usr/local/bin --strip-components=2 package/bin/workerd
# esbuild and the TypeScript 7 native tsc (package/lib/tsc beside its lib.*.d.ts) for script builds (03 §9.2)
RUN case "$TARGETARCH" in       amd64|"") a=x64; eb=9573bb2233aab0f9ea7647d5cca9726113cc1768de61d66b17267f4db84488f6; ts=7ecad6f67377e831856367ab062ef394f21506a611405bf8ac0ff039348637d3 ;;       arm64) a=arm64; eb=a96dbfa41d3ef5dbd1ef22b1c10d5187be9267e86093a870f06402a7ec931596; ts=c83d931ac9dd7549cde6e71246aa9d6a9812843023df3e277fe3b5dcf41dd0ea ;;     esac  && curl -sSfL --retry 5 --retry-all-errors --retry-delay 5 -o /tmp/eb.tgz "https://registry.npmjs.org/@esbuild/linux-$a/-/linux-$a-0.28.2.tgz"  && echo "$eb  /tmp/eb.tgz" | sha256sum -c - && tar xzf /tmp/eb.tgz -C /usr/local/bin --strip-components=2 package/bin/esbuild  && curl -sSfL --retry 5 --retry-all-errors --retry-delay 5 -o /tmp/ts.tgz "https://registry.npmjs.org/@typescript/typescript-linux-$a/-/typescript-linux-$a-7.0.2.tgz"  && echo "$ts  /tmp/ts.tgz" | sha256sum -c - && mkdir -p /opt/tsc && tar xzf /tmp/ts.tgz -C /opt/tsc --strip-components=1 package/lib
# the Tailwind v4 standalone CLI for UI Kit compiles (19 §6.3), pinned with the release's sha256 (glibc builds; the
# release also has -musl ones)
RUN case "$TARGETARCH" in       amd64|"") a=x64; tw=e47695cee3f0d90623a91f3939b08bdee610eb5ad99340adff9d4145b284d6cc ;;       arm64) a=arm64; tw=ffcd0d21dbd7c605dc12743ff0c0b47debc963c86b399674084c1c8f2c96ecad ;;     esac  && curl -sSfL --retry 5 --retry-all-errors --retry-delay 5 -o /usr/local/bin/tailwindcss "https://github.com/tailwindlabs/tailwindcss/releases/download/v4.3.5/tailwindcss-linux-$a"  && echo "$tw  /usr/local/bin/tailwindcss" | sha256sum -c - && chmod 755 /usr/local/bin/tailwindcss
# bundled GeoIP (02 §3.4, OD-35): DB-IP City Lite + ASN Lite, CC BY 4.0 (attribution in NOTICE); refreshed at runtime
# by Ket.Ingest.Jobs.RefreshGeoIP when KET_GEOIP_AUTO_UPDATE=true
ARG GEOIP_MONTH=2026-11
# each file must download, decompress and carry the mmdb metadata marker, or the build fails
# shortcut: no sha256 pin per GEOIP_MONTH, add one when the monthly bump is scripted
RUN mkdir -p /geoip && for e in city asn; do       curl -sSfL --retry 5 --retry-all-errors --retry-delay 5 -o /tmp/$e.gz "https://download.db-ip.com/free/dbip-$e-lite-$GEOIP_MONTH.mmdb.gz"       && gunzip -c /tmp/$e.gz > /geoip/dbip-$e-lite.mmdb && grep -q MaxMind.com /geoip/dbip-$e-lite.mmdb       && rm /tmp/$e.gz || exit 1;     done
# KRM (26 §11.4): every binary of the krm-v$KRM_VERSION release, checked against its SHA256SUMS, for
# /krm/v1/download and the self-monitor; the release workflow (.github/workflows/krm.yml) runs first. KRM versions follow
# Ket's; an empty KRM_VERSION builds an image without KRM.
ARG KRM_VERSION=""
ARG KRM_RELEASE_URL=""
COPY deploy/docker/krm-dist.sh /src/krm-dist.sh
RUN sh /src/krm-dist.sh "$KRM_RELEASE_URL" "$KRM_VERSION" "$TARGETARCH" /opt/ket/krm

FROM debian:trixie-20261104-slim
# libsctp1: ERTS's socket NIF dlopens it at boot, else it logs an =ESOCK WARNING to stdout (breaks `ket eval` output)
RUN apt-get update && apt-get install -y --no-install-recommends libstdc++6 libssl3t64 libncurses6 libsctp1 ca-certificates \
 && rm -rf /var/lib/apt/lists/* && useradd --system --create-home --home-dir /var/lib/ket ket && install -d -o ket -g ket /var/lib/ket/symcache
COPY --from=build /out /opt/ket
COPY --from=build --chown=ket:ket /geoip /var/lib/ket/geoip
COPY --from=build /usr/local/bin/workerd /usr/local/bin/workerd
COPY --from=build /usr/local/bin/ket-symbolizer /usr/local/bin/ket-symbolizer
COPY --from=build /usr/local/bin/esbuild /usr/local/bin/esbuild
COPY --from=build /opt/tsc /opt/tsc
COPY --from=build /usr/local/bin/tailwindcss /usr/local/bin/tailwindcss
COPY --from=ui-vendor /opt/ket/ui-vendor /opt/ket/ui-vendor
COPY --from=build /opt/ket/krm /opt/ket/krm
USER ket
# the image runs as non-root, which cannot delegate a cgroup subtree (workerd, ket-symbolizer); see README
# "Resource limits for scripts"
ENV LANG=C.UTF-8 KET_WORKERD_MODE=nocgroup KET_SYMBOLIZER_MODE=nocgroup KET_TSC_BIN=/opt/tsc/lib/tsc
# KRM_IMAGE: the published KRM image, for the docker install command of a node (empty: Ket asks to fill it in)
ARG KRM_IMAGE=""
ENV KET_KRM_DIST_DIR=/opt/ket/krm KET_KRM_BIN=/opt/ket/krm/krm KET_KRM_IMAGE=$KRM_IMAGE
# container defaults so `docker run` needs only KET_SECRET_KEY_BASE and the ClickHouse credentials: KET_DATA_DIR puts the
# embedded libSQL app DB (file:/var/lib/ket/app.db), WAL, objects, GeoIP and symcache in the volume, and ClickHouse
# is the compose service name; never default a secret
ENV KET_PUBLIC_URL=http://localhost:8080 KET_DATA_DIR=/var/lib/ket KET_CH_URL=http://clickhouse:8123/ket
# public listener (KET_HTTP_PORT) and admin/health port (KET_ADMIN_PORT); app DB, WAL, objects and GeoIP live in the volume
EXPOSE 8080 9090
VOLUME /var/lib/ket
# any `ket` command: `docker run <image> doctor`, `... migrate clickhouse duckdb`, `... eval EXPR`, `... remote`
ENTRYPOINT ["/opt/ket/bin/ket-entry"]
CMD ["start"]

# ghcr.io/<org>/ket: OTP release (01 §3.3, §10.1). Build from the repo root: docker build -f deploy/docker/Dockerfile .
# Build toolchain pins match mise.toml / scripts/dev.Dockerfile.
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
COPY server/native native
# workerd config template and host worker are compiled into Ket.Scripts.Runtime.Proc
COPY runtime/capnp /src/runtime/capnp
COPY runtime/host /src/runtime/host
RUN mix release --path /out
# workerd for the scripts runtime (03 §3), pinned with the tarball's sha256 (03 §16 supply chain)
ARG TARGETARCH
RUN case "$TARGETARCH" in       amd64|"") a=64; sum=ea2c2fa9849666d460a572f02d21b3e057a0ebaba23af49386e9b4dee5ef7faf ;;       arm64) a=arm64; sum=2680e5abc2498bb8e44506666d870c97aa6585c7f7e39bb5dbcf5b0b6857f35f ;;       *) echo "unsupported TARGETARCH $TARGETARCH" >&2; exit 1 ;;     esac  && curl -sSfL -o /tmp/wd.tgz "https://registry.npmjs.org/@cloudflare/workerd-linux-$a/-/workerd-linux-$a-1.20261120.1.tgz"  && echo "$sum  /tmp/wd.tgz" | sha256sum -c -  && tar xzf /tmp/wd.tgz -C /usr/local/bin --strip-components=2 package/bin/workerd
# bundled GeoIP (02 §3.4, OD-35): DB-IP City Lite + ASN Lite, CC BY 4.0 (attribution in NOTICE); refreshed at runtime
# by Ket.Ingest.Jobs.RefreshGeoIP when KET_GEOIP_AUTO_UPDATE=true
ARG GEOIP_MONTH=2026-11
# each file must download, decompress and carry the mmdb metadata marker, or the build fails
# shortcut: no sha256 pin per GEOIP_MONTH, add one when the monthly bump is scripted
RUN mkdir -p /geoip && for e in city asn; do       curl -sSfL -o /tmp/$e.gz "https://download.db-ip.com/free/dbip-$e-lite-$GEOIP_MONTH.mmdb.gz"       && gunzip -c /tmp/$e.gz > /geoip/dbip-$e-lite.mmdb && grep -q MaxMind.com /geoip/dbip-$e-lite.mmdb       && rm /tmp/$e.gz || exit 1;     done

FROM debian:trixie-20261104-slim
RUN apt-get update && apt-get install -y --no-install-recommends libstdc++6 libssl3t64 libncurses6 ca-certificates \
 && rm -rf /var/lib/apt/lists/* && useradd --system --create-home --home-dir /var/lib/ket ket
COPY --from=build /out /opt/ket
COPY --from=build --chown=ket:ket /geoip /var/lib/ket/geoip
COPY --from=build /usr/local/bin/workerd /usr/local/bin/workerd
USER ket
# the image runs as non-root, which cannot delegate a cgroup subtree; see README "Resource limits for scripts"
ENV LANG=C.UTF-8 KET_WORKERD_MODE=nocgroup
ENTRYPOINT ["/opt/ket/bin/ket"]
CMD ["start"]

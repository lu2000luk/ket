# ghcr.io/<org>/ket: OTP release (01 §3.3, §10.1). Build from the repo root: docker build -f deploy/docker/Dockerfile .
# Build toolchain pins match mise.toml / scripts/dev.Dockerfile.
FROM hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261104 AS build
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH MIX_ENV=prod
# Rust is for ecto_libsql and the future ket_wire NIF (rustler).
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
RUN mix release --path /out

FROM debian:trixie-20261104-slim
RUN apt-get update && apt-get install -y --no-install-recommends libstdc++6 libssl3t64 libncurses6 ca-certificates \
 && rm -rf /var/lib/apt/lists/* && useradd --system --create-home --home-dir /var/lib/ket ket
COPY --from=build /out /opt/ket
USER ket
ENV LANG=C.UTF-8
ENTRYPOINT ["/opt/ket/bin/ket"]
CMD ["start"]

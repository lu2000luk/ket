# Dev/test image for scripts/dmix: pinned Elixir/OTP plus C and Rust toolchains for NIF deps.
FROM hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261104
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* && mix local.hex --force && mix local.rebar --force \
 && curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.100.0 -c rustfmt,clippy

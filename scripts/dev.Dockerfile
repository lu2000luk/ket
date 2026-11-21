# Dev/test image for scripts/dmix: pinned Elixir/OTP plus C and Rust toolchains for NIF deps.
FROM hexpm/elixir:1.20.5-erlang-29.1.2-debian-trixie-20261104
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH
RUN apt-get update && apt-get install -y --no-install-recommends build-essential git curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* && mix local.hex --force && mix local.rebar --force \
 && curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.100.0 -c rustfmt,clippy
# workerd for the scripts runtime tests (03 §3); same pin and checksum as deploy/docker/Dockerfile
RUN curl -sSfL -o /tmp/wd.tgz https://registry.npmjs.org/@cloudflare/workerd-linux-64/-/workerd-linux-64-1.20261120.1.tgz \
 && echo "ea2c2fa9849666d460a572f02d21b3e057a0ebaba23af49386e9b4dee5ef7faf  /tmp/wd.tgz" | sha256sum -c - \
 && tar xzf /tmp/wd.tgz -C /usr/local/bin --strip-components=2 package/bin/workerd && rm /tmp/wd.tgz

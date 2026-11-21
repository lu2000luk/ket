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
# esbuild and the TypeScript 7 native tsc for the script build pipeline (03 §9.2); same pins as deploy/docker/Dockerfile
RUN curl -sSfL -o /tmp/eb.tgz https://registry.npmjs.org/@esbuild/linux-x64/-/linux-x64-0.28.2.tgz \
 && echo "9573bb2233aab0f9ea7647d5cca9726113cc1768de61d66b17267f4db84488f6  /tmp/eb.tgz" | sha256sum -c - \
 && tar xzf /tmp/eb.tgz -C /usr/local/bin --strip-components=2 package/bin/esbuild && rm /tmp/eb.tgz \
 && curl -sSfL -o /tmp/ts.tgz https://registry.npmjs.org/@typescript/typescript-linux-x64/-/typescript-linux-x64-7.0.2.tgz \
 && echo "7ecad6f67377e831856367ab062ef394f21506a611405bf8ac0ff039348637d3  /tmp/ts.tgz" | sha256sum -c - \
 && mkdir -p /usr/local/lib/ket-tsc && tar xzf /tmp/ts.tgz -C /usr/local/lib/ket-tsc --strip-components=1 package/lib \
 && ln -s /usr/local/lib/ket-tsc/lib/tsc /usr/local/bin/tsc && rm /tmp/ts.tgz

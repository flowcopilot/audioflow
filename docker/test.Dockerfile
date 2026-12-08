# Linux image for the hk pre-push checks that need Linux native libraries or
# services: the combined ML, media, WebRTC, SFU and MoQ build profile (with
# PostgreSQL), the sfu/ and releases/ projects, and the LiveKit SDK
# compatibility and hot-upgrade tests. The Elixir and OTP versions match mise.toml.
# scripts/docker-test.sh builds it and keeps deps, _build and tool caches in
# named volumes, so the host checkout and its macOS builds are never touched.
FROM node:24.22.2-bookworm-slim AS node
FROM ghcr.io/astral-sh/uv:0.13.6 AS uv
FROM hexpm/elixir:1.20.4-erlang-29.1.2-debian-bookworm-20261027

# Native deps: bundlex NIFs (FFmpeg, Opus, SRTP precompiled), ex_dtls (OpenSSL
# through pkg-config) and the PortAudio plugin. The ffmpeg CLI builds video
# test fixtures. PostgreSQL backs the call store tests; its port is pinned
# because the package picks the next free one when the build host uses 5432.
RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl ffmpeg git pkg-config libssl-dev portaudio19-dev \
    postgresql \
  && rm -rf /var/lib/apt/lists/* \
  && sed -i 's/scram-sha-256$/trust/' /etc/postgresql/*/main/pg_hba.conf \
  && sed -i 's/^port = .*/port = 5432/' /etc/postgresql/*/main/postgresql.conf

# Node and uv at the mise.toml versions, for sfu/compat (livekit-client in
# headless Chromium, and the Python SDK).
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
  && ln -s ../lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx
COPY --from=uv /uv /uvx /usr/local/bin/

# Chromium's system libraries, for the Playwright version in sfu/compat/js.
# compat/run.sh downloads the browser itself into the cached ~/.cache volume.
RUN npx -y playwright@1.65.1 install-deps chromium-headless-shell \
  && rm -rf /var/lib/apt/lists/* /root/.npm

# Rust NIFs: ex_sctp (sfu/, WebRTC data channels) and ex_moq (lib_moq). Same
# toolchain as mise.toml.
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
  | sh -s -- -y --profile minimal --default-toolchain 1.100.0
ENV PATH=/root/.cargo/bin:$PATH

# The relay for test/moq_test.exs. membrane_moq_plugin's CI uses this version,
# which speaks ex_moq 0.2's protocol.
RUN cargo install moq-relay --version 0.14.14 --locked \
  && rm -rf /root/.cargo/registry /root/.cargo/git

RUN mix local.hex --force && mix local.rebar --force

# The hot-upgrade test copies the release sources and checks the live call.
RUN apt-get update \
  && apt-get install -y --no-install-recommends python3 rsync \
  && rm -rf /var/lib/apt/lists/*

ENV MIX_ENV=test \
  AUDIOFLOW_ML=1 \
  AUDIOFLOW_MEDIA=1 \
  AUDIOFLOW_WEBRTC=1 \
  AUDIOFLOW_SFU=1 \
  AUDIOFLOW_MOQ=1 \
  AUDIOFLOW_POSTGRES_URL=postgres://postgres@127.0.0.1:5432/audioflow_test \
  LANG=C.UTF-8

WORKDIR /app

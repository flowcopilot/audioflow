# AudioFlow contributor guide

AudioFlow is an Elixir voice-agent runtime. Tool versions are in `mise.toml`
(`mise install`; OTP 29 and Elixir 1.20). Docs are Astro Starlight pages in
`site/src/content/docs/docs/`.

## Build profiles

Optional source directories and dependencies turn on with `=1` flags. Each flag
combination has its own build directory, so profiles do not overwrite each other
(`_build/<profile>`). Run `mix deps.get` once for each combination.

- `AUDIOFLOW_ML=1`: `lib_ml` (Bumblebee, EXLA models).
- `AUDIOFLOW_MEDIA=1`: `lib_media` (Membrane, PortAudio).
- `AUDIOFLOW_WEBRTC=1`: `lib_webrtc` (ex_webrtc).
- `AUDIOFLOW_SFU=1`: `lib_sfu` (BEAM SFU pieces).
- `AUDIOFLOW_MOQ=1`: `lib_moq` (Media over QUIC through Membrane). Needs
  `AUDIOFLOW_MEDIA=1`.

The directory name is `core`, `ml`, `media` or `ml_media`, plus `_webrtc`,
`_sfu` and `_moq` when those flags are set. Examples: `AUDIOFLOW_MEDIA=1` uses `_build/media`; ML and media together use
`ml_media`; all five use `ml_media_webrtc_sfu_moq`. A source file under a flagged
directory compiles only when its flag is set. Gate its tests the same way.

## Tests

- `mix test` runs the core suite. The pre-push hook also runs
  `examples/avatar/server_test.exs` and `mix run examples/telephony-loopback.exs`.
- Media tests need `AUDIOFLOW_MEDIA=1`, for example
  `AUDIOFLOW_MEDIA=1 mix test test/playback_test.exs test/pcm_source_test.exs`.
- `test/test_helper.exs` excludes slow tags unless a variable is `1`:
  `AUDIOFLOW_MODEL_TESTS` (`:model`), `AUDIOFLOW_PIPELINE_TESTS`
  (`:pipeline_model`, also needs ML and media; artifacts go to
  `AUDIOFLOW_PIPELINE_ARTIFACT_DIR`), `AUDIOFLOW_DISTRIBUTED_TESTS`
  (`:distributed`), `AUDIOFLOW_HTTP_MODEL_TESTS` (`:http_model`).
- External services skip a test when unset: `AUDIOFLOW_POSTGRES_URL` (call
  store), `AUDIOFLOW_PGVECTOR_URL` (`scripts/validate_pgvector.sh` starts a
  database), `AUDIOFLOW_SPEEX_EXECUTABLE`, `AUDIOFLOW_SMART_TURN_MODEL` and
  `AUDIOFLOW_SMART_TURN_PYTHON`.
- MoQ relay tests (`test/moq_test.exs`, `AUDIOFLOW_MEDIA=1 AUDIOFLOW_MOQ=1`)
  skip without a `moq-relay` binary on `PATH` or in `MOQ_RELAY`.
- Add a regression test with each fix. Do not add tests whose only purpose is
  to show that removed code stays removed.

## Separate Mix projects

`sfu/`, `ui/`, `examples/chat/` and `releases/` have their own `mix.exs`,
deps and formatter. Run `mix deps.get`, `mix format` and `mix test` inside the
directory. The root project does not compile them.

## Git hooks

`hk` (`hk.pkl`) installs with `mise install`. Never skip it with `--no-verify`.

- `commit-msg`: Conventional Commit check.
- `pre-commit`: linters and formatters (rumdl, ruff, oxlint, `mix format`,
  `mix credo diff` against `HEAD`, gitleaks, whitespace, shellcheck).
- `pre-push`: the pre-commit set, plus full-tree Credo and secret checks,
  typecheck, Dialyzer, dependency audits, core tests, and the telephony
  loopback. Docker runs the combined build, the media, ML, and WebRTC
  profiles separately, and the SFU, release, LiveKit, and hot-upgrade tests.
  The hook also checks the website build, the dashboard and chat tests
  and asset builds, and the RTVI and avatar clients. Steps run only when
  their files changed.
- `hk check` runs the slow set on demand.
- GitHub Actions only builds and deploys the website. Run tests and other
  checks locally in `hk`.

## All-profiles build in Docker

`scripts/docker-test.sh` typechecks and tests the combined ML, media, WebRTC,
SFU and MoQ build in a Linux container (`docker/test.Dockerfile`, same Elixir and
OTP as `mise.toml`). The image has `moq-relay`, PostgreSQL (each run sets
`AUDIOFLOW_POSTGRES_URL` to a fresh database), Node, uv and Chromium's libraries,
so the MoQ relay, call store and LiveKit compatibility tests run there.
`deps`, `_build` and `tmp` live in named volumes per checkout, so host builds stay
untouched. Pass a command to run something else in it, e.g.
`scripts/docker-test.sh mix test test/webrtc_test.exs`. It needs a running Docker
daemon. Use `hk check --all --step optional-profiles-docker` to test the
media, ML, and WebRTC profiles one at a time.

## macOS notes

- On the host, WebRTC and SFU tests fail with
  `ExLibSRTP.Native.Nif.unifex_create/0 is undefined` when Homebrew links OpenSSL 4:
  the precompiled libsrtp2 loads `@rpath/libcrypto.3.dylib`, and `openssl@3` is
  keg-only. Run those tests through `scripts/docker-test.sh` instead of changing
  the host OpenSSL setup.
- `examples/chat` picks the native profile on macOS, and its tests expect the demo
  profile. Run them with `CHAT_PROFILE=demo mix test`. The `chat-test` hook step does.

## Benchmarks

`mix bench.hot` runs `bench/hot_paths.exs` (single process CPU paths). Others:
`mix run bench/concurrency.exs` (telephony codecs across 1 to 500 calls) and
`AUDIOFLOW_MEDIA=1 mix run bench/playback.exs` (playback underruns). Compare
runs on an idle machine.

## Commits

Use Conventional Commits with a scope: `perf(playback): keep one pipeline per
output`. Make one commit for each logical change. Do not add co-author or
tool attribution lines.

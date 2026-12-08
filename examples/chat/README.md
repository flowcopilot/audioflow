# AudioFlow chat

A local LiveView chat over one AudioFlow session per browser tab. Type a
message, or record one with the microphone. While you record, the user message
shows a live transcript. The reply text streams into the conversation, the
reply audio plays as it arrives, and each reply keeps an audio player for
replay. Two always-on modes keep the microphone open from **Start
conversation** to **Stop**: **OpenAI live conversation** (OpenAI Realtime) and
**Local Moshi full duplex**. The UI uses
[live_shadcn](https://live-shadcn-storybook.fly.dev/) and its AI Elements
components.

The page shows only the provider, its voice, the conversation controls, a short
status and the conversation. Setup, limits and privacy details are in this
README. Turn-based modes keep transcript saving and playback diagnostics in
collapsed **Settings** and **Diagnostics** sections.

The native profile runs models on Apple Silicon through MLX (macOS 26.2+).
Linux defaults to a credential-free synthetic demo. Remote providers work in
the demo build too: choose a provider in the page after setting server variables.
No provider or native model verification is implied by a successful demo.

## Run on Linux / without model downloads

```sh
cd examples/chat
export CHAT_PROFILE=demo
mix setup
mix phx.server
# regression tests (no credentials):
mix test
```

Demo STT returns a fixed “Hello”, replies echo the input and output PCM is silent.
It tests session wiring, not recognition or synthesis. No EMLX, EXLA, Bumblebee
or model downloads are needed. Use the same profile for all Mix commands.

## Always-on OpenAI live conversation

This mode uses `AudioFlow.Duplex` with `AudioFlow.Duplex.OpenAIRealtime` over
one server-side WebSocket to OpenAI Realtime. It needs no media build and no
model download.

```sh
cd examples/chat
export CHAT_PROFILE=demo CHAT_MODE=openai
export OPENAI_API_KEY=... OPENAI_REALTIME_MODEL=gpt-realtime
mix setup
mix phx.server
```

Open <http://localhost:4000>, select the voice, click **Start conversation**
once and allow the microphone. Talk normally. The microphone stays open until
you click **Stop**:

- The browser streams 80 ms chunks of 24 kHz PCM all the time, also silence and
  also while the reply plays.
- OpenAI server VAD detects each utterance and starts the spoken reply. The
  client never commits input or requests a reply.
- When you start to speak during a reply, OpenAI cancels the reply, and the
  browser stops the queued reply audio at once. The microphone stays open.
  The browser reports how much of the reply it played (audio clock minus the
  output latency), and the server truncates the reply in the OpenAI history to
  that part (`conversation.item.truncate`), capped to the audio it received.
- All utterances of one call share one OpenAI conversation. A new call starts
  a new conversation. **Clear text** clears the page only.
- Your speech shows as a transcript message (`gpt-4o-mini-transcribe`), and
  each reply as one assistant message.

The key stays on the server: the adapter reads it only to connect, and the
browser never sends or receives it. `OPENAI_REALTIME_ENDPOINT` (optional,
`ws://` or `wss://` without user information) replaces the OpenAI endpoint,
for example for a proxy.

Limits (in addition to the shared limits below): the browser queues at most
60 s of reply audio; if a reply is longer, the rest of that reply is dropped.
Provider errors stop the call and show the provider error code only. Tool
calls are not supported and stop the call. The truncation uses browser
playback time, not acoustic delivery: it does not prove that you heard the
audio, and the transcript text of a truncated reply on the page is not cut.
Use headphones; the browser requests echo cancellation, and without it the
model can hear its own voice.

## Full duplex conversation with local Moshi

This mode has no turns. The microphone stays open, and Moshi audio plays at
the same time. You can speak while Moshi speaks; your speech does not stop the
playback. It uses `AudioFlow.Duplex` with `AudioFlow.Duplex.Moshi`. It needs
`AUDIOFLOW_MEDIA=1` (Ogg Opus through Membrane) and no Whisper, Qwen or Kokoro
download. The demo profile starts no native model.

1. Start the Moshi server in a separate terminal. The model
   `kyutai/moshika-mlx-q4` loads from the Hugging Face cache
   (`~/.cache/huggingface/hub/models--kyutai--moshika-mlx-q4`). If the cache is
   empty, the first start downloads approximately 5 GB. `HF_HUB_OFFLINE=1`
   prevents network access when the model is in the cache.

   ```sh
   HF_HUB_OFFLINE=1 uvx --python 3.12 --from moshi_mlx python -m moshi_mlx.local_web \
     -q 4 --hf-repo kyutai/moshika-mlx-q4 --no-browser --port 8998
   ```

2. Start the chat in full duplex mode:

   ```sh
   cd examples/chat
   export CHAT_PROFILE=demo AUDIOFLOW_MEDIA=1 CHAT_MODE=moshi
   mix setup
   mix phx.server
   ```

3. Open <http://localhost:4000>, click **Start conversation** and allow the
   microphone. Click **Stop** to end the conversation.

Use the same three variables for all Mix commands of this profile. The build
goes to `_build/demo_media`, so it does not reuse modules from another profile
(`_build` native, `_build/demo` demo, `_build/native_media` native with media).
Without `CHAT_MODE=moshi`, select **Local Moshi full duplex** in the Provider
list and click **Apply**.

The server reads the model endpoint only from `AUDIOFLOW_MOSHI_ENDPOINT`
(default `ws://127.0.0.1:8998/api/chat`). The value must be a `ws://` or
`wss://` URL without user information. Browser events never select the
endpoint.

Status and errors show next to the controls: **Connecting…**, **Live**,
**Conversation ended** or **Stopped by an error** with the reason (for
example `connect_failed` when the Moshi server does not run, or the microphone
error). The text input, the record button, the pause controls and the
recordings control are not available in this mode. Moshi does not transcribe
you, so only the model text shows. A pause of 1.5 s in the model text starts a
new message.

Limits:

| Item | Limit |
| --- | --- |
| Input chunk | exactly 3,840 bytes: 80 ms of 24 kHz mono s16le PCM. Other sizes are refused. |
| Resampling | continuous box filter from the capture rate to 24 kHz. Capture below 24 kHz fails. |
| Input before the model handshake | dropped |
| Input that waits for a server acknowledgement | 4 chunks (320 ms) |
| Input that waits to be sent | 12 chunks (960 ms); the oldest chunk is dropped first |
| Input lead (`AudioFlow.Duplex` `:max_input_lead_ms`) | 2 s. Moshi: input that the model has not answered. OpenAI: input ahead of the wall clock since the call started, so silence never fills it. More is refused with `overloaded` and dropped. |
| Queued model audio in the browser | Moshi 1 s, OpenAI 60 s ahead of the playback clock; later chunks are dropped |
| Time | 15 s to the model handshake; 30 s without accepted input ends the conversation; 30 min in total |
| Conversation messages | the latest 200, 4,000 bytes each |

**Diagnostics** (collapsed) shows the sent and dropped input chunks, the
queued playback, the dropped model audio and the interruptions. These limits
apply to both always-on modes. Each conversation has a generation number; the
browser and the server ignore events of an earlier generation. Stop, an
error, a microphone failure or disconnection, a LiveView disconnect and a
server stop release the microphone, the queued playback and the model
connection. The Moshi server serves one connection at a time.

Use headphones. The browser requests echo cancellation, but AudioFlow does not
verify it. Without headphones, Moshi can hear its own voice. Microphone access
requires `localhost` or HTTPS.

## Run native models on Apple Silicon

The repository `mise.toml` pins Erlang, Elixir, Node.js, and
[uv](https://docs.astral.sh/uv/). Model downloads use Elixir's `hf_hub` and
need no Python. Kokoro also needs `espeak-ng`, which mise does not provide.

```sh
mise install
brew install espeak-ng
cd examples/chat
CHAT_PROFILE=native mix setup
CHAT_PROFILE=native mix phx.server
```

Open <http://localhost:4000>. Set `PORT` to use another port, and
`LOG_LEVEL=debug` to log each LiveView event. Signing keys change on each restart
unless you set `CHAT_SECRET_KEY_BASE` to a secret of at least 64 bytes.

## Models

Select the models in the page. The first selection of a model downloads it.
When a new model is ready, it applies to the next stage call without clearing
conversation history. An active transcription keeps its model until it ends.

| Stage | Models | Runtime |
| --- | --- | --- |
| Speech recognition | Whisper tiny, small, large v3 turbo | Bumblebee on the EMLX GPU backend |
| Speech recognition | Qwen3-ASR 0.6B and 1.7B | a vLLM server at `CHAT_ASR_BASE_URL`, through ReqLLM |
| Reply | Qwen3 0.6B, 1.7B, 4B, and 8B, 4-bit | native EMLXAxon Qwen3 generation |
| Speech | Kokoro 82M, four voices | Transmuter on the EMLX GPU backend |

The page shows an estimate of the loaded model weights. The largest
combination is about 8.2 GB. Compiled kernels and caches use more memory.
The defaults are Whisper small, Qwen3 1.7B, and the `af_heart` voice. Set
`CHAT_STT`, `CHAT_LLM`, or `CHAT_VOICE` to a model ID from `lib/chat/catalog.ex`
to change the startup selection.

Measured on an Apple M5 with 24 GB of memory, after the first turn:

| Models | First text | First audio |
| --- | ---: | ---: |
| Whisper small, Qwen3 1.7B | 0.9 s | 1.5 s |

The first turn after a switch compiles the new model. It took up to 6 s to the
first audio.

Speech recognition uses the common `AudioFlow.STT` interface: local Whisper
through `AudioFlow.STT.Bumblebee`, and external services through
`AudioFlow.STT.ReqLLM`. Bumblebee has no Qwen3-ASR model, so Qwen3-ASR needs a
separate vLLM server, for example `vllm serve Qwen/Qwen3-ASR-1.7B`. Set
`CHAT_ASR_BASE_URL` when it does not listen on `http://localhost:8000/v1`. vLLM
needs a supported GPU; it does not use the Apple GPU. Model checkpoints for
the reply stage use hf_hub's cache, by default
`~/.cache/huggingface/hub/models--OWNER--REPO/snapshots/REVISION`.
The pinned revisions in `Chat.Catalog` are passed unchanged, and this directory
is passed directly to EMLXAxon's checkpoint loader. Old `audioflow_chat` CLI
downloads are not reused or deleted; the first selection downloads a new copy.

Reply downloads use `hf_hub ~> 0.3.1` (locked to 0.3.1), compatible with the
chat's Elixir 1.18+ and Req 0.7 dependencies. It is included in native builds
and demo tests, not demo development/production builds. To change its cache,
set `config :hf_hub, :cache_dir, "/absolute/cache/path"` before downloading.
Version 0.3.1 documents a per-call `:cache_dir` option but its filesystem code
uses application configuration; the wrapper does not mutate that global setting.

Every selection checks the repository listing, even with a cached config.
hf_hub reuses completed files, writes downloads to `.incomplete` files and
renames them only after success. A failed snapshot raises with repository,
revision and failure details; retrying fetches missing files. This requires
Hub metadata access even for a fully cached snapshot. It does not verify
existing nonempty files against remote checksums. An abrupt VM/OS crash can
leave hf_hub lock files under the cache's `locks/` directory; remove stale
locks only after ensuring no downloader is running.

The behavior above was checked against the
[0.3.1 download source](https://github.com/North-Shore-AI/hf_hub_ex/blob/v0.3.1/lib/hf_hub/download.ex),
[HTTP source](https://github.com/North-Shore-AI/hf_hub_ex/blob/v0.3.1/lib/hf_hub/http.ex)
and [filesystem source](https://github.com/North-Shore-AI/hf_hub_ex/blob/v0.3.1/lib/hf_hub/fs.ex).
Run the real library against a local HTTP fixture, without Apple hardware,
credentials or model downloads:

```sh
CHAT_PROFILE=demo MIX_ENV=test mix deps.get
CHAT_PROFILE=demo mix test test/hf_test.exs
```

EMLX is pinned to a commit on its main branch. Release 0.5.0 cannot compile
Whisper, which has non-finite constants. `Chat.EMLXCompiler` removes the
`:batch_keys` option that `Nx.Serving` passes and EMLX rejects.

## Audio

The browser records mono audio and converts it to 16 kHz s16le PCM. It sends
new audio every 0.5 seconds. The current speech recognition model transcribes
the recording so far, one request at a time, and the user message shows that
text. When you stop recording, the complete audio is one session turn, and its
transcript replaces the live text. A recording stops after 30 seconds.

A new recording, a typed message, or the Stop button cancels the current reply
and stops playback. Microphone access requires `localhost` or HTTPS.

## Components

`live_base`, `live_shadcn`, and `live_ai_elements` come from a pinned
live_shadcn commit. Set `LIVE_SHADCN_PATH` to a local checkout to use it
instead. `alert`, `badge`, `button`, `card`, `collapsible`, `empty`, `field`, `item`,
`native-select`, and `spinner` were copied with `mix ui.add`; `mix ui.sync`
reports upstream changes. The shadcn style sheets in `assets/css/upstream` are
pinned to the commit in live_shadcn's `registry/UPSTREAM.json`.

## Remote providers and per-tab controls

The provider form applies settings by starting a **new chat**; it never silently
replays or discards history during a turn. Stop recording/generation first.
Native model selections remain shared across tabs, as before. Remote pipeline
settings are per tab. Browser events contain selection IDs and PCM, never keys.
Export credentials in the server shell before `mix phx.server`:

| Selection | Required server variables | Optional variables / controls |
| --- | --- | --- |
| Remote chain | `DEEPGRAM_API_KEY`, `CHAT_HTTP_ENDPOINT` (full chat-completions URL), `CHAT_HTTP_MODEL` | `DEEPGRAM_MODEL` (default nova-3), `CHAT_HTTP_API_KEY`; language en/es/fr/de/ro applies to STT and TTS |
| ElevenLabs TTS in chain | `ELEVENLABS_API_KEY`, `ELEVENLABS_VOICE_ID` | `ELEVENLABS_MODEL` (default eleven_multilingual_v2) |
| Cartesia TTS in chain | `CARTESIA_API_KEY`, `CARTESIA_VOICE_ID` | `CARTESIA_MODEL` (default sonic-3.6); API version 2026-08-14 |
| OpenAI live conversation (always on) | `OPENAI_API_KEY`, `OPENAI_REALTIME_MODEL` | `OPENAI_REALTIME_ENDPOINT`; page voice marin/cedar; input/output 24 kHz |
| Gemini speech-to-speech (turn-based) | `GEMINI_API_KEY`, `GEMINI_LIVE_MODEL` (include models/ prefix) | Provider default voice/language; input 16 kHz, output 24 kHz |

Missing variables produce a visible error and keep the existing chat active.
Provider account/model/voice availability must be checked with your account.
See [provider contracts](https://flowcopilot.github.io/audioflow/docs/features/providers/). The chained pipeline supports
text and microphone messages with text history. Gemini speech-to-speech accepts
only committed microphone utterances, opens a fresh provider connection each
turn, and has **no history replay**. OpenAI live conversation is described above. The language control applies only to the remote
chain; the OpenAI voice control only to OpenAI. Local voices use Kokoro's control.
The browser actually converts microphone samples to the selected rate using a
box filter; it rejects capture below that rate. This is basic speech conversion,
not a high-quality resampler. Only local STT provides partial transcriptions;
remote STT runs once on the committed utterance. Capture is bounded to 30 seconds.
Browser echoCancellation/noiseSuppression requests do not establish implemented
or verified acoustic echo cancellation in AudioFlow.

## Playback, timing, and recording privacy

The AudioContext clock acknowledges only elapsed scheduled PCM, every 100 ms
and on flush. Suspended contexts do not advance; queued buffers are not counted.
A token rejects acknowledgements from earlier turns. Stop/new input flushes
playback even after generation has finished. Cancellation conservatively keeps
only complete aligned chained speech chunks covered by acknowledgements;
it can undercount by one reporting interval. Gemini speech-to-speech deltas have
no proven text/audio alignment; no heard-text history or native provider
truncation is claimed. Replay players do not modify conversation history. First-text,
first-audio, total generation time and acknowledged playback are separate values;
they do not measure acoustic latency.

Recording is off by default and not available in the always-on modes. In
**Settings**, click **Save redacted transcripts** between turns to persist bounded JSON event
metadata with **all text replaced by `[REDACTED]`** and no audio. It deliberately
does not attempt selective PII detection. Controls list, download and delete the
current tab's artifacts. Disable deletes that tab's store. Bounds: 1,024 events,
128 KiB buffered per turn, 256 KiB per artifact, 20 artifacts and one hour age;
retention runs every minute and on access. A failed/oversized recording does not
stop inference. Stores are private temporary directories (0700, files 0600),
deleted on normal disconnect; abrupt process/OS failure can leave a directory
under `$TMPDIR/audioflow-chat-*` requiring operator cleanup. This localhost
example does not implement durable user authentication, backup erasure or a
production recording service. In-memory conversation text and WAV replay remain
until New chat/disconnect, independently of recording consent. Avoid debug event
logging with sensitive data; text is filtered from Phoenix event logs.

## Standalone transports

Use the [official Pipecat SDK RTVI client](../rtvi-client) for the standalone
custom transport with typed input and audio output; follow its README for the
server command, npm setup and client connection. Use
[`telephony-loopback.exs`](../telephony-loopback.exs) for the credential-free paced
telephony/Telnyx reordering exercise (`MIX_ENV=test mix run examples/telephony-loopback.exs`
from the repository root). These transports are separate runnable examples,
not modes of this microphone chat, and the chat page does not link to them.

The [standalone network publisher](../network/README.md) runs actual encoded
PCMU/VP8 two-peer negotiation with `AUDIOFLOW_WEBRTC=1 mix run
examples/network/publish.exs` (run `AUDIOFLOW_WEBRTC=1 mix deps.get` first;
OpenSSL development headers/ABI required). It is **not a Session PCM bridge**.
For finite LiveAvatar LITE utterances, export `LIVEAVATAR_API_KEY` and
`LIVEAVATAR_AVATAR_ID` on the server, then run `mix run
examples/network/publish.exs --avatar speech-24k-mono-s16le.pcm` with <=10 seconds
of exactly 24 kHz mono PCM. Follow that README for authenticated LiveKit viewing,
provider-track playback and remote cleanup requirements. HTTP/WebSocket fixture
tests do not establish actual provider-generated video or lip-sync. Actual
local peer negotiation, when tested in that example, is distinct from fixtures;
this chat change does not claim to have run it.

For the standalone RTVI demo: from the repo root run `MIX_ENV=test mix run
--no-halt examples/rtvi-client/server.exs`; in `examples/rtvi-client` run
`npm ci && npm run sample` and enter the printed endpoint. Its custom transport
supports typed input/audio output, not microphone or camera tracks.

Chat validation commands:

```sh
cd examples/chat
CHAT_PROFILE=demo mix test
CHAT_PROFILE=demo AUDIOFLOW_MEDIA=1 mix test
node --test assets/test/
CHAT_PROFILE=demo mix assets.build
```

The JS tests use a simulated AudioContext clock and microphone, not a browser
speaker. The OpenAI LiveView tests use a local WebSocket peer with the OpenAI
Realtime event format, not OpenAI. With `AUDIOFLOW_MEDIA=1`, the Moshi LiveView
tests use a local WebSocket peer with the Moshi wire format, not the Moshi
model.

Implementation validation on Linux (synthetic/local fixtures only): 7 chat
ExUnit tests, 1 simulated AudioContext test, and 51 relevant core tests passed;
Tailwind and Rolldown asset builds passed. Core command from the repository root
(reuses the fetched chat dependencies/build cache):

```sh
MIX_DEPS_PATH=examples/chat/deps MIX_BUILD_PATH=examples/chat/_build/test \
  mix test test/session_test.exs test/session_speech_test.exs \
  test/session_history_test.exs test/recording_test.exs \
  test/recording_runtime_test.exs test/playout_test.exs test/remote_providers_test.exs
```

This validates server/UI events, recording cleanup/privacy/bounds, cancellation,
acknowledgements and local protocol fixtures. It does not verify Apple models,
provider credentials, browser capture/speaker behavior or actual WebRTC peer
negotiation. `npm install` reported 6 dependency audit findings (2 low, 4 moderate);
no breaking dependency upgrades were made as part of this feature.

### Provisional interruption / real browser pause

In the collapsed **Diagnostics** section of the turn-based modes, **Pause
playback** requests a provisional interruption (10 s). **Resume** continues the
same turn, worker, queued speech and speech checkpoints. **Confirm stop**, the 10-second candidate
deadline, the original turn timeout, or an endpoint failure cancels and flushes.
Resume must be acknowledged before the candidate deadline too. This is an
explicit manual test control, not an automatic microphone/VAD classifier.

Chat opts into `AudioFlow.PausableOutput` through `Chat.Output`. Web Audio
`suspend()`/`resume()` operations are serialized and acknowledged only after
their promises resolve, with turn and candidate tokens. A false candidate does
not commit, truncate or otherwise change history. Confirmation uses the existing
heard-prefix policy (complete text chunks covered by rendered-PCM progress).
Completed generation with queued browser audio can also be paused/resumed.

The Session retains at most one deferred emit, backpressuring the worker rather
than collecting generated speech in an unbounded pause queue. Its original
per-turn timeout, byte and event limits remain effective. Chat has a hard total
16 MiB payload limit and 4096 events per turn; its browser schedules that finite
PCM queue, rather than implementing a sliding latency window. A paused adapter
must tolerate blocked emits; upstream providers may still buffer or time out.

Playback progress comes from elapsed segments on the AudioContext clock, which
freezes during suspension. Future scheduled segments contribute zero. This is
browser rendering progress, **not proof of physical acoustic delivery**; device
latency, muting and operating-system buffers cannot be measured here. The demo
produces silence; use local or remote TTS to hear continuity. Pause affects the
streamed Web Audio endpoint, not the separate WAV replay element.

Only this browser endpoint implements the new contract. Native Playback,
telephony, WebRTC and other legacy outputs have not gained device pause support:
Session returns `{:error, :unsupported}` for outputs without both control
callbacks. `Output.interrupt/3` retains its older transcript-filter/cancel
behavior. No provider-side pause, automatic VAD integration, or universal
endpoint support is claimed.

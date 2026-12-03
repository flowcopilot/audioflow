---
title: Media over QUIC
description: Publish agent speech to a MoQ relay and listen to a caller's broadcast, through Membrane.
---

[Media over QUIC](https://doc.moq.dev/) (MoQ) sends media through relays over
QUIC or WebTransport. Publishers open a broadcast and its tracks. Subscribers
read the tracks they need. Browsers can connect without WebRTC signaling.

AudioFlow uses Membrane's
[`membrane_moq_plugin`](https://github.com/membraneframework/membrane_moq_plugin),
which wraps the Rust MoQ libraries through
[`ex_moq`](https://github.com/membraneframework/ex_moq). Enable it with both
flags:

```sh
AUDIOFLOW_MEDIA=1 AUDIOFLOW_MOQ=1 mix deps.get
```

`ex_moq` compiles a Rust NIF, so the build needs the Rust toolchain from
`mise.toml`. The plugin asks for `membrane_h26x_plugin ~> 0.10`. AudioFlow
overrides that to 0.11 because the plugin only uses its decoder configuration
records.

## Agent speech: `AudioFlow.MoQ.Output`

`AudioFlow.MoQ.Output` implements `AudioFlow.Output`. Use it as the session's
`:output`:

```elixir
{:ok, output} =
  AudioFlow.MoQ.Output.start_link(
    url: "https://relay.example.com",
    broadcast: "room/42/agent"
  )

{:ok, session} = AudioFlow.start_session(session_options ++ [output: {AudioFlow.MoQ.Output, output}])
```

The output runs a Membrane pipeline for its whole lifetime: paced PCM goes to
`Membrane.Opus.Encoder` and then to `Membrane.MoQ.Sink`. The sink publishes one
Opus track (`:track`, default `"audio"`) and lists it in both the hang and the
MSF catalogs. Turns reuse the same connection and broadcast.

TTS audio can be mono PCM at any rate. It is resampled to 48 kHz and sent in
20 ms frames on a fixed clock. Because the encoder and the sink hold at most one
frame, a barge-in flush stops publishing within about 20 ms. Audio pushed before
the relay connects waits in the bounded queue (`:max_queue_packets`, 2 s by
default).

If the relay is unreachable or the session drops, the output fails. Calls
return `{:error, reason}`, and the owner receives
`{AudioFlow.MoQ.Output, pid, {:error, reason}}`. The output does not reconnect
on its own. Start a new one.

## Caller speech: `AudioFlow.MoQ.Input`

`AudioFlow.MoQ.Input` is a Membrane pipeline. It connects `Membrane.MoQ.Source`
to the Opus decoder and then to the same resampler, voice detector and session
sink as [Membrane input](../../guides/membrane-input/):

```elixir
{:ok, _supervisor, input} =
  AudioFlow.MoQ.Input.start_link(
    url: "https://relay.example.com",
    broadcast: "room/42/caller",
    session: session,
    vad: {Your16kHzDetector, detector_options}
  )
```

The pipeline waits until the broadcast is announced. It then listens to the
`:track` you name, or to the first Opus track in the catalog. Confirmed speech
cancels the agent's reply, the same as on other transports. When the track ends,
changes format, or its subscription fails, the pipeline removes the chain behind
it. The next matching track then starts with fresh voice input. A disconnect
stops the pipeline. The observer receives
`{AudioFlow.MoQ.Input, pid, event}` with `{:track, name}`,
`{:track_ended, name}` and `{:disconnected, reason}`, plus the session sink's
notifications.

## Relays and tests

Point both ends at any [moq-relay](https://doc.moq.dev/bin/relay). Use
`disable_tls_verify?: true` only with a self-signed local relay. For example,
run the agent on `room/<id>/agent` and the browser on `room/<id>/caller`, with
moq.dev's web components on the browser side.

`test/moq_test.exs` checks the queue, flush and failure behaviour without a
relay. Its loopback tests, which go from output through a relay to input and a
session, run only when `moq-relay` is on `PATH` or `MOQ_RELAY` points to it.

MoQ and its Elixir bindings are young (`ex_moq` 0.x), so expect API changes
between releases.

---
title: Bring your own text agent
description: Give any Agent Client Protocol agent a voice, without rebuilding it in AudioFlow.
---

AudioFlow handles audio: voice detection, speech-to-text, speech synthesis,
interruption and transports. Your text agent can stay where it is. If it speaks
the [Agent Client Protocol](https://agentclientprotocol.com) (ACP), AudioFlow
starts it as a subprocess and sends it each user turn as a prompt. The agent keeps
its own conversation, tools, MCP servers and model. AudioFlow speaks its reply.

```elixir
{:ok, agent} =
  AudioFlow.ACP.start_link(
    command: "my-agent",
    args: ["--acp"],
    cwd: "/srv/my-agent",
    env: [
      {"HOME", System.fetch_env!("HOME")},
      {"ANTHROPIC_API_KEY", System.fetch_env!("ANTHROPIC_API_KEY")}
    ]
  )

{:ok, session} =
  AudioFlow.start_session(
    stt: stt,
    llm: {AudioFlow.Adapters.ACP, agent: agent},
    tts: tts
  )
```

`start_link/1` returns after the agent has answered `initialize` and opened its
ACP session. It fails when the executable is missing, the agent exits, or the
agent speaks another protocol version.

## Which agents

Any program that speaks ACP over stdio works: an agent you wrote with one of
the [ACP SDKs](https://agentclientprotocol.com/libraries/typescript) (TypeScript,
Python, Rust, Kotlin, Java), or a coding agent with an ACP entry point, such as
`gemini --acp`, `opencode acp`, or the `claude-agent-acp` and `codex-acp`
adapters. Check each agent's documentation for its command and credentials.

Agents write for a screen. Ask yours for short, plain sentences without
Markdown, lists or code, because the reply is read aloud as it arrives.

## One agent process for each call

One `AudioFlow.ACP` process holds one ACP session, which is one conversation.
Start one for each call, next to the session, and stop it when the call ends.
Session [history](../history/) is not needed, because the agent remembers earlier
turns. With history on, the adapter sends only the last user message.

To continue a conversation later, store `AudioFlow.ACP.session_id/1` and pass it
back as `:session_id`. The client then calls `session/load` in place of
`session/new`. Start fails with `:load_session_unsupported` when the agent does
not advertise `loadSession`.

## Speech and interruption

The reply streams as `agent_message_chunk` updates. The adapter groups the text
into sentences with `AudioFlow.TextChunks`, so speech starts before the agent
finishes. Text before a tool call is spoken before the tool runs, so the caller
hears "Let me check" while the agent works.

When the user interrupts, the session kills the turn task. The client sees the
task exit and sends `session/cancel`. Permission requests that arrive after that
get the `cancelled` outcome. The next prompt waits until the agent has answered
the cancelled one, so prompts never overlap.

Turn errors:

- `{:agent_error, error}`: the agent answered the prompt with a JSON-RPC error.
- `{:empty_response, stop_reason}`: the turn ended without text.
- `:text_too_large`: the reply passed `:max_text_bytes` (default 16384). The
  prompt is cancelled.
- `{:agent_down, reason}`: the client stopped, for example because the agent
  exited.

## Permissions and capabilities

AudioFlow offers no file system or terminal methods. Agents that need those use
their own tools. Every other request from the agent gets a JSON-RPC "method not
found" error.

A voice caller cannot click "Allow". Tool permission requests are answered by the
`:permission` option:

- `:reject` (default): pick the agent's `reject_once` or `reject_always` option.
- `:allow`: pick `allow_once` or `allow_always`.
- A one-argument function gets `%{tool_call: map, options: list}` and returns
  `:allow`, `:reject`, `{:select, option_id}` or `:cancel`.

```elixir
permission = fn %{tool_call: call} ->
  if call["kind"] in ["read", "search", "fetch"], do: :allow, else: :reject
end

AudioFlow.ACP.start_link(command: "my-agent", permission: permission)
```

## Environment

The subprocess gets only `PATH` and the locale from the node, so node secrets do
not leak into it. Pass what the agent needs with `:env`. Many agents need `HOME`
for their configuration, and an API key. MCP servers in ACP form go in
`:mcp_servers` and reach the agent with the session.

## Durable calls

A durable call starts its session again from an `AudioFlow.Agent` module. The
ACP process is not part of the call record, so start it in your own supervision
tree for each call, and save its session ID where you save the call. Pass that
ID back as `:session_id` when the call starts again.

## Limits

Only text replies are spoken. Images, audio and resources in agent messages are
skipped, and so are thoughts, plans and tool output. Prompts are text only. ACP
authentication methods are not called; configure credentials through `:env`.
Tests use a scripted fake agent. They do not cover any particular agent product.

## Why AudioFlow has its own client

ACP has no official Elixir SDK. The Elixir clients that exist
([Arbor ACP](https://github.com/trust-arbor/arbor_acp), which
[Jido Harness](https://github.com/agentjido/jido_harness) uses, and
[ExMCP](https://hex.pm/packages/ex_mcp)) are built for coding agents. Their
prompt call blocks, and session updates past a queue of 32 are dropped by
default; a dropped chunk is a missing word in a spoken reply. Arbor ACP and Jido
Harness also compile a native process helper. A voice turn needs a small part
of the protocol, so `AudioFlow.ACP` implements that part with no dependencies:
every reply chunk reaches the turn (bounded by `:max_text_bytes`), and an
interruption maps to `session/cancel`.

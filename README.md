# Agent Listen

**Give your AI agent ears to re-check what was actually said.** Agent Listen records selected audio locally on your Mac, builds a rough on-device speech index, and lets your agent hear the original sound behind a search hit whenever exact wording, corrections, or open questions matter.

**English** · [日本語](README.ja.md) · [Download for Apple silicon (macOS 26+)](https://github.com/kazuhideoki/agent-listen/releases/latest) · [Privacy & deletion](SECURITY.md) · [Command guide](docs/usage.md) · [Architecture](docs/architecture.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/concept-en-dark.svg">
  <img alt="Agent Listen concept diagram: local rolling recording and Apple Speech drafts on your Mac, on-demand original audio verification by your AI agent, and macOS-approved permanent snapshots and notes." src="docs/images/concept-en-light.svg">
</picture>

> **Question** — How long should we retain the audit log? Can we enable automatic deletion?
>
> **Draft hit at 09:00** — “The retention period is 30 days.”
>
> **Listening note** — At 09:00:03 the speaker corrects the first number. At 09:00:05 they confirm **90 days**. At 09:00:08 they say automatic deletion is still pending.

A local draft locates the minute; listening to the original audio catches the correction that changes what you build. *(Synthetic voice check.)*

## Privacy and control at a glance

- **Always local until you ask.** Recording, Ogg Opus clipping, and Apple Speech indexing run on your Mac without Python, FFmpeg, cloud transcription, or background model calls.
- **Native macOS confirmations.** A fresh installation starts **paused**. Resuming capture, adding sources, changing storage paths, lowering retention, archiving, enrolling a speaker, and `forget` all require a native macOS dialog.
- **Scoped sharing.** Only search hits, notes, glossary hints, and specific audio clips or speaker samples you ask an agent to inspect enter a model session. [See what each operation shares](SECURITY.md).
- **Explicit source boundaries.** Each source has its own timeline. Selecting a browser can capture audio from **every tab and window** of that browser. Pause anytime from the menu bar or with `agent-listen pause`, and trim recent rolling audio with `forget --last 15m`.

<a id="install"></a>

## Setup

Requires an **Apple silicon Mac running macOS 26 or later**.

### 1. Install the app

Download the signed ZIP from [Releases](https://github.com/kazuhideoki/agent-listen/releases/latest), extract it, and move `AgentListen.app` to `/Applications`. When opened on a new store, it places a **pause icon** in the menu bar without starting capture.

### 2. Hand setup to your agent (recommended)

Paste this prompt into the coding agent you already use (Codex, Claude Code, Antigravity, or another compatible harness):

```text
Set up Agent Listen for this environment: https://github.com/kazuhideoki/agent-listen

Use /Applications/AgentListen.app/Contents/MacOS/agent-listen to connect the bundled skills for this harness, then read and follow Initial Setup & Verification in skills/agent-listen-admin/SKILL.md. Check the speech locale, candidate audio apps, and listening route with me before making changes. Do not launch the app or start recording unless I explicitly ask.
```

Once connected, start a **fresh agent session** so the harness discovers both bundled skills:
- **[agent-listen](skills/agent-listen/SKILL.md)** — locates discussions, verifies original audio, and proposes timestamped notes or archives.
- **[agent-listen-admin](skills/agent-listen-admin/SKILL.md)** — handles initial setup, capture sources, locale, retention, diagnostics, and `forget`.

<details>
<summary>Manual CLI and skill setup</summary>

The bundled CLI works directly from `/Applications/AgentListen.app/Contents/MacOS/agent-listen`. Link the skills for your harness:

| Harness | Command | Destination |
| --- | --- | --- |
| Codex and compatible agents | `/Applications/AgentListen.app/Contents/MacOS/agent-listen skill install` | `~/.agents/skills` |
| Claude Code | `/Applications/AgentListen.app/Contents/MacOS/agent-listen skill install --target claude` | `~/.claude/skills` |
| [Antigravity App and CLI](https://antigravity.google/docs/customization-discovery/?tab=cli) | `/Applications/AgentListen.app/Contents/MacOS/agent-listen skill install --target antigravity` | `~/.gemini/config/skills` |

Optionally add `agent-listen` to `~/.local/bin` and persist it in your shell profile (for example `~/.zshrc`):

```sh
mkdir -p "$HOME/.local/bin"
ln -s /Applications/AgentListen.app/Contents/MacOS/agent-listen "$HOME/.local/bin/agent-listen"
# Add ~/.local/bin to PATH in ~/.zshrc if needed, then verify:
agent-listen doctor
```

</details>

### 3. Verify your first listening round-trip (optional)

`agent-listen doctor` verifies paths, skill links, and whether `codex` is on `PATH`, **not** model authentication or audio delivery. To test the full loop when you have permission to record and share a short test clip:

1. Open Agent Listen if it is stopped. On an existing installation, opening the app can resume recording automatically. If paused, resume recording from the menu bar (or ask your agent to run `resume` and approve on your Mac), then grant macOS microphone / system audio access. The first local draft may download Apple Speech assets.
2. Speak a 15–20 second test phrase with a correction (for example: *“Set audit retention to 30 days—actually make that 90 days, and leave auto-deletion open.”*). Then wait about 15–20 seconds after you finish speaking. The correction may fall in the next 15-second chunk. If search misses it, check whether local drafts are still processing.
3. Ask a fresh agent session:

> Use agent-listen to find the discussion about audit retention in the last 10 minutes. Verify the correction in the original audio, give me timestamps, and do not save a permanent copy.

Use `agent-listen pause` to stop recording. It keeps existing audio. If you choose to delete audio, review the time range on your Mac before confirming. `agent-listen forget --last 15m` deletes **all rolling audio from every source in the last 15 minutes**, including unrelated conversations.

## Browse the library

Open **Agent Listen** or choose **Library** from the menu bar (Launch at login keeps the window closed). Click the recording status at the top left to inspect sources, indexing, and storage or to pause and resume. Press **⌘/** for the searchable [shortcut list](docs/usage.md#library-shortcuts).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/library-en-dark.png">
  <img alt="Agent Listen Library window showing a timestamped listening note, recording status, and playback bar." src="docs/images/library-en-light.png">
</picture>

- **Notes** displays saved Markdown notes. Click any clock time such as `14:32:15` to replay that moment when the note links an archived `snapshot_id`.
- **Audio** lists saved snapshots with amber markers for track gaps, speed controls, five-second skip, and bounded two-minute streaming without leaving temporary clip files.
- **Speakers** previews and manages optional voice reference samples. Enrolling or deleting a reference always uses native macOS review and confirmation.
- **Local drafts (⌘D)** streams the last 12 hours of on-device speech by source, following live chunks and letting you preview original audio while rolling storage still holds it.

Use **⌘P** for Quick open, **⌘⇧F** to search across the library with highlighted excerpts, **⌘F** inside a note or Local drafts, and **⌘K** for item actions (including copying Markdown, plain text, paths, or a ready-to-run `verify` command).

## Listening routes and tested environments

Recording, local search, Library playback, and Ogg Opus clipping are **model-independent**. For original-audio verification, the listening skill selects a route based on session capability:

| Route | When it is used | Requirements & tested setup |
| --- | --- | --- |
| **Direct audio** ([contract](skills/agent-listen/references/direct.md)) | The active session can feed `clip-slice` (`audio/ogg` mono Opus) to an audio-capable model and detect omitted input | Tested with **Codex CLI 0.179.0** + **`gpt-6.3-astra`** ([Codex procedure](skills/agent-listen/references/direct-codex.md)) |
| **Delegated audio** (`listen` / `verify`) | The active session lacks direct audio input or a verified adapter (e.g. Claude Code, Antigravity, or text-only models) | Spawns an ephemeral, read-only `codex` worker ([details](SECURITY.md#listening-worker)). Tested with **Codex CLI 0.179.0** + **`gpt-6.3-astra`** (`model` configurable in Settings or `config.toml`) |

Model availability and quotas depend on your provider account, and your harness may prompt for host permission to run `agent-listen` or `codex`.

## CLI essentials

All commands print JSON except `clip-slice`, which writes Ogg Opus bytes or Base64. Intervals `[START, END)` use Unix milliseconds or ISO 8601 timestamps with an explicit UTC offset.

```sh
agent-listen status
agent-listen find --minutes 60 retention audit
agent-listen notes retention

start='2026-01-02T09:00:00+09:00'
end='2026-01-02T09:01:00+09:00'
agent-listen activity "$start" "$end"
agent-listen draft "$start" "$end" --source microphone
agent-listen verify "$start" "$end" --source microphone \
  --question "Which number was confirmed, and what remained open?"
```

Rolling storage defaults to **7 days** and **10 GB** (whichever limit is reached first); approved archives, saved notes, and speaker references persist until you remove them.

```sh
agent-listen pause --for 30m
agent-listen resume
agent-listen sources discover
agent-listen storage
agent-listen forget --last 15m
```

[Command & storage guide](docs/usage.md) · [Observation format](skills/agent-listen/references/observation.md) · [Build & release](docs/build.md)

## Build from source

With Xcode 26+, stable Rust, CMake, and Python 3 on macOS 26+, run `make check` and `make release` to produce `dist/AgentListen.app` (ad hoc signed locally). Run `make install` to build and update `/Applications/AgentListen.app`, or `make install APP="/path/to/AgentListen.app"` for an extracted release. See [local installation](docs/build.md#local-installation) for signing details.

Contributions are welcome—use synthetic audio in tests and keep personal recordings, transcripts, and diagnostics out of issues and pull requests.

[MIT License](LICENSE). Third-party notices are bundled in `Contents/Resources`.

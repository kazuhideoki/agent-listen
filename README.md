# Agent Listen

**Let an agent check what was actually said.** Agent Listen records selected audio on a Mac. It builds a rough local speech index and lets your agent hear the original sound behind a search result. A later session can reuse a timestamped note or listen again.

[Download for Apple silicon](https://github.com/kazuhideoki/agent-listen/releases/latest) · [Listening skill](skills/agent-listen/SKILL.md) · [Privacy and deletion](SECURITY.md) · [Architecture](docs/architecture.md)

> **Question** — How long should we retain the audit log? Can we enable automatic deletion?
>
> **Draft hit at 09:00** — “The retention period is 30 days.”
>
> **Listening note** — At 09:00:03 the speaker corrects the first number. At 09:00:05 they confirm **90 days**. At 09:00:08 they say automatic deletion is still pending.

A search hit locates the discussion. The correction changes what you would implement. This example comes from a synthetic voice check.

## How it works

1. **Record locally.** Choose a microphone and individual apps in the menu bar. Each source has its own timeline. Apple Speech builds searchable drafts on the Mac.
2. **Find the right minute.** Search notes and drafts. If the index is still catching up, check signal activity and finalized audio directly.
3. **Listen to the evidence.** An audio-capable session can hear the selected clip directly. A text-only agent can ask an ephemeral Codex worker to listen. Both paths preserve gaps and distinguish a proposal from a decision.
4. **Keep useful moments.** With approval, archive a meeting and write observations in Markdown. The note records which seconds were actually heard. Follow-up questions can go back to the same audio after rolling storage expires.

## Install

The signed release targets **Apple silicon and macOS 26 or later**. Recording, search and Ogg Opus export run without Python, FFmpeg, a cloud transcription service or a model subscription.

1. Download the ZIP from [Releases](https://github.com/kazuhideoki/agent-listen/releases/latest). Extract it, move `AgentListen.app` to `/Applications` and open it. Look for the **pause icon** in the menu bar.
2. Open **Recording sources**. The microphone is selected initially. Choose any permitted apps. A browser source can include audio from **every tab**. In **Settings**, check the speech locale and retention.
3. Choose **Resume recording** only when you have permission to record. Confirm on the Mac and allow the requested microphone or system audio access. The first local draft may require a language download.
4. Add the bundled CLI to your shell. These commands leave any existing command in place.

```sh
mkdir -p "$HOME/.local/bin"
ln -s /Applications/AgentListen.app/Contents/MacOS/agent-listen "$HOME/.local/bin/agent-listen"
export PATH="$HOME/.local/bin:$PATH"
agent-listen doctor
```

Keep `~/.local/bin` on the PATH used by your agent. If the link already exists, check `command -v agent-listen` before making changes.

### Browse the library

Open Agent Listen or choose **Library** from its menu bar icon. Launch at login keeps the window closed. The window follows the Mac’s light or dark appearance. Select the status at the top left to check recording sources, storage and indexing or to pause and resume. Use **⌘/** for the searchable [shortcut list](docs/usage.md#library-shortcuts).

- **Notes** shows saved Markdown, including notes without audio. Click a clock time such as `09:03:21` to listen when the note identifies a saved recording with `snapshot_id` and the time falls within it.
- **Audio** lists saved recordings by end time. Amber marks gaps on each track and on the player. Filter for recordings without notes, seek, skip five seconds or change speed. Playback reads up to two minutes at a time and leaves no clip files.
- **Speakers** lists registered references by audio file modification time. Previewing a voice pauses a playing recording and resumes it afterwards. Ask the agent to [register a voice sample](docs/usage.md#optional-speaker-references) to hear the proposed audio and confirm its name on your Mac. Deleting a reference from its detail pane requires native confirmation.

Use **⌘⇧F** to search across all three tabs or **⌘F** to find text in a note. **⌘K** and the row context menu offer the same actions. Copy the original Markdown, plain text, file path, IDs or a verification command. Running the copied `verify` command sends up to 20 minutes of audio from the current playhead (or the start) to the listening worker.

Open **Local drafts** with **⌘D** to check the last 12 hours by source. Select a timestamp to preview the original while it is still available. The view follows new drafts until you scroll up. Use **Jump to latest** to resume following. Text can outlive audio when storage is limited.

Closing the library stops playback and leaves the recorder running in its previous state.

### Connect an agent

Run the install command for the harness you use, then start a fresh session. The links point to the two skills bundled inside the app and follow app updates.

| Harness | Command | Destination |
| --- | --- | --- |
| Codex and compatible agents | `agent-listen skill install` | `~/.agents/skills` |
| Claude Code | `agent-listen skill install --target claude` | `~/.claude/skills` |
| [Antigravity App and CLI](https://antigravity.google/docs/customization-discovery/?tab=cli) | `agent-listen skill install --target antigravity` | `~/.gemini/config/skills` |

The [listening skill](skills/agent-listen/SKILL.md) handles conversation questions. The [administration skill](skills/agent-listen-admin/SKILL.md) handles recording, storage and diagnostics.

> Use agent-listen to find the discussion about retention in the last hour. Check the correction and the response in the audio. Give me timestamps and flag anything still open. Do not save a permanent copy.

Direct listening needs a session that accepts Ogg audio from a tool. Delegation needs a signed-in `codex` CLI on PATH with an audio-capable model. We tested Codex CLI 0.179.0 and `gpt-6.3-astra`. Model access and usage limits depend on the account. The model is configurable in Settings. A harness may require separate permission to run the CLI or read the returned note.

**Before using a model**, check that you can share the selected content. Recording and indexing run locally. Search hits, notes, questions, glossary terms, clips and explicitly chosen voice references can enter model sessions. [See what each operation shares](SECURITY.md).

## Use the CLI

Wait for the first 15-second chunk to finish. Check the recording state and search recent drafts.

```sh
agent-listen status
agent-listen find --minutes 60 retention audit
agent-listen notes retention
```

Choose a window from the results. Replace these example timestamps with your own. Use an explicit UTC offset or Unix milliseconds. The end is exclusive.

```sh
start='2026-01-02T09:00:00+09:00'
end='2026-01-02T09:01:00+09:00'
agent-listen activity "$start" "$end"
agent-listen draft "$start" "$end" --source microphone
agent-listen clip "$start" "$end" --source microphone
```

Inspect `gaps` and `clip_id`. To listen locally, redirect `agent-listen clip-slice CLIP_ID` to a private `.ogg` file and open it in an Opus player. Exported copies have their own lifetime. To ask an authorized Codex worker instead, run a focused check.

```sh
agent-listen verify "$start" "$end" --source microphone \
  --question "Which number was confirmed? What was deferred?"
```

Read the Markdown file at the returned `file` path. Check `listened_ranges`, `gaps` and `limitations` before relying on the result. A successful read cannot establish that the interpretation is correct.

### Recording controls

```sh
agent-listen pause --for 30m
agent-listen resume
agent-listen sources discover
agent-listen config show
agent-listen storage
```

A plain `pause` lasts until explicitly resumed. The app remembers recording state across restarts. Enable **Launch at login** only if you want it. Changing a storage path leaves existing files where they are.

The defaults are **7 days** and **10 GB** of rolling audio, whichever limit is reached first. Archives, saved notes and voice references remain until you remove them. `forget --last 15m` asks for confirmation on the Mac and keeps those permanent files.

[Command and storage guide](docs/usage.md) · [Observation format](skills/agent-listen/references/observation.md) · [Build and release](docs/build.md)

## Build from source

On a Mac with Xcode 26 or later, a current stable Rust toolchain, CMake and Python 3, run `make check` and `make release`. The result is `dist/AgentListen.app`. Local builds use an ad hoc signature by default.

To build and update `/Applications/AgentListen.app` in one step, run `make install`. To install an extracted release, use `make install APP="/path/to/AgentListen.app"`. A running recorder restarts with a brief gap. See [local installation](docs/build.md#local-installation) for signing and destination options.

Contributions are welcome. Use synthetic inputs in tests and keep personal recordings, transcripts and diagnostics out of issues and pull requests.

[MIT license](LICENSE). The release includes third-party notices in `Contents/Resources`.

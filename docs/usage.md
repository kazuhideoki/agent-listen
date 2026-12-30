# Command and storage guide

Use `agent-listen --help` or add `--help` to any subcommand. Successful commands print JSON, except `clip-slice`, which writes audio bytes or Base64. Pass times as Unix milliseconds or ISO 8601 timestamps with an offset. The end time is exclusive.

## Library shortcuts

The sidebar filter, Quick open and Search library match **all** whitespace-separated terms in any order. A note can match across its title, text, file name, date and audio sources. Search normalizes width, compatibility characters and case. The CLI `find` and `notes` commands still treat terms as alternatives.

| Shortcut | Action |
| --- | --- |
| ⌘P | Open a note, recording, speaker or Local drafts |
| ⌘K | Search actions for the current item, including Copy Markdown and Reveal in Finder |
| ⌘C | Copy selected text. In an open note with no selection, copy the displayed body. Text fields retain normal editing behavior |
| ⌘/ | Search shortcuts by category, name or key |
| ⌘F | Find in the open note, filter Local drafts, or focus the sidebar filter on other tabs |
| ⌘G / ⌘⇧G | Next / previous match. Return and Shift-Return also work in the find field |
| ⌘⇧F | Search the library with up to three highlighted excerpts per note. Counts refer to matches in the Markdown file, including its title |
| ⌘1–9 / ⌘0 | Select the first ten results. Hold ⌘ to see numbers. In Settings, ⌘1–5 changes pages |
| ⌘B / ⌘⇧B | Hide or show the sidebar / switch focus between panes |
| ↑ ↓ or ⌃P ⌃N | Move through the list or picker |
| Esc | Close the frontmost picker or search, then clear the filter |
| ⌘⌥P / Space | Play or pause. Space stays available for text input |
| ⌘⌥← / ⌘⌥→ | Skip back / forward five seconds |
| ⌘D | Open Local drafts |
| ⌘R / ⌘, / ⌘W | Refresh / open Settings / close window |

The player remains attached to the audio you started while you browse other items. Select its title to return to the recording. The information button on a note shows its IDs and folded technical fields. Copy Markdown preserves the original file contents. Copy plain text uses the rendered body.

Local drafts show the last 12 hours and refresh every five seconds. Combine the source filter with ⌘F to find paragraphs containing all search terms. Esc closes the search first. Consecutive speech in one draft is grouped for up to 15 seconds, stopping at sentence boundaries, pauses of two seconds or more, and changes in audio availability. Select the time to preview a paragraph or use its segment menu for a shorter interval. Space and ⌘⌥P pause and resume the current preview. When no draft is playing or paused, ⌘⌥P controls the library player.

A ready row can still have expired audio. Pending, failed, silent and empty rows describe transcription, independently of audio availability. A preview plays up to two minutes of the selected segment. Retry requests go through the recorder. No draft editing is available.

In Settings → Recording, choose the microphone and applications, then save. Adding a source or enabling transcription still requires confirmation. Settings → Diagnostics shows the latest local checks and links recording failures to their sources.

## Find a discussion

| Command | What to check |
| --- | --- |
| `notes [TERMS…]` | Up to 20 matching Markdown files, newest filenames first. Open the relevant file to see actual listening coverage. |
| `find [TERMS…] --minutes 60 [--at END]` | Minute previews from the preceding window plus matching saved notes across dates. Use up to 1,440 minutes. Terms are alternatives. |
| `draft START END` | Local speech segments and per-chunk status including pending, empty or failed. Narrow the range if `truncated` is true. |
| `activity START END` | Signal groups, recorded sources and gaps, even before drafts are ready. Specify expected sources to see gaps for missing tracks. |

Use `--source microphone` or `--source application:com.example.Call`. Repeat the option for multiple tracks. Use `sources list` to check configured source IDs. With no source selection, a clip can include **all** available sources in the interval. Select only those you need.

Signal groups can span pauses. A draft hit can contain mistakes, especially on names, negation and chunk boundaries. Check the following exchange for corrections. A harness can use its existing calendar integration to locate a meeting. A scheduled attendee list alone cannot identify a voice.

## Listen and keep evidence

```sh
start='2026-01-02T09:00:00+09:00'
end='2026-01-02T09:01:00+09:00'
agent-listen clip "$start" "$end" --direct --source microphone
```

Use `--direct` with explicit sources to work from finalized chunks as soon as they exist. Clip creation always reads audio independently of drafts. Check `available` and `gaps`. No coverage is an error. For an issued clip, use offsets relative to the clip start and stay inside `duration_ms`.

```sh
umask 077
agent-listen clip-slice CLIP_ID --offset-ms 5000 --duration-ms 10000 > excerpt.ogg
```

This writes a separate file that you must manage yourself. Use 1× playback for decisions. Optional `--speed 1.25` and `--speed 1.5` are for overviews. Multiply playback offsets by the speed to estimate source time.

- `listen START END --source SOURCE` asks the configured audio worker for a chronological observation.
- `verify START END --source SOURCE --question "What exception did they discuss?"` focuses the worker on a specific question.
- Both accept `--glossary "term, name"`, `--direct` and repeated `--speaker ID`. They return a private, temporary Markdown path. Get permission before sharing any material with a model.
- Each clip or listening request can cover up to 20 minutes. Split longer meetings at topic boundaries. For a text-only follow-up, use the parent's note. Verify consequential details by listening again.

To keep a permitted recording, run `archive START END --source SOURCE` and approve the request on the Mac. Select up to three hours. The dialog shows the requested range and the boundaries of whole chunks. Save a note following the [observation format](../skills/agent-listen/references/observation.md) in the returned `month_dir`. Include the `snapshot_id`, actual listening ranges and limitations. The archive is separate from the note. To prepare a directory without audio, use `notes --init-month YYYY-MM`.

Replay within the archived range with `clip START END --snapshot YYYY-MM/recording-ID --source SOURCE`. The same `--snapshot` option works on `listen` and `verify`. Choose either `--snapshot` or `--direct`.

### Optional speaker references

`speakers list` returns the authorized local inventory. `speakers clip ID` issues a reference clip. For a delegated check, use only the few relevant IDs. A worker sees the selected identifiers and audio. State the basis for any attribution and flag ambiguity.

After saving a note or archive, the agent may offer one clear 5–20 second speaking turn. You can also request registration directly. A suggested name is tentative. No background matching or voice embedding database is involved.

```sh
agent-listen speakers check START END --source microphone --source application:com.example.Call
agent-listen speakers add START END --source microphone --source application:com.example.Call --name 'Suggested name'
agent-listen speakers remove speaker-001
```

Use the same explicit sources as the original listening. Both `check` and `add` accept `--snapshot ID` for saved recordings. The check reads only the selected interval, requires full coverage and selects a single track without saving a sample. A single faint 100 ms block on one other track is tolerated only with a clearly stronger main track. Repeated or louder interference disqualifies the candidate. A call track may contain multiple voices. Check the sound yourself.

With AgentListen.app running, `add` opens a three-minute Mac review window. Play the exact WAV, check for noise or overlapping speech, and enter or correct the display name (`--name` is optional). Cancel to discard it. Register keeps it indefinitely under an automatically allocated ID. A duplicate name creates a separate entry. Preview saved samples in Library → Speakers.

Removal asks for separate confirmation and clears the reference and its identifiable cached speaker clips from the current directories. Recordings, archives and notes remain. If cleanup fails, retry removal with the same ID. A nonempty `pending_cleanup` lists reference IDs still needing cleanup. If the newly registered ID is listed, registration succeeded and only its cleanup marker remains. Do not register it again. A positive `unidentified_clips` means cached audio with damaged metadata was left in place because ownership could not be verified. Existing `speakers/names.json` entries and permitted PCM WAV files up to 60 seconds continue to work.

## Operate the recorder

| Operation | CLI |
| --- | --- |
| Inspect the app and speech queue | `status`, `doctor` |
| Pause indefinitely or for a duration | `pause`, `pause --for 30m` |
| Resume with confirmation | `resume` |
| List available apps | `sources discover` |
| Change capture | `sources add application:com.example.Call`, `sources remove microphone` |
| Enable login startup | `autostart on` |
| Inspect size and limits | `storage` |
| Retry failed native speech jobs | `retry` |
| Request time-bounded deletion | `forget --last 15m` |
| Check or remove a bundled skill link | `skill status --target claude`, `skill uninstall --target claude` |

A timed pause can be extended or made indefinite. To restart earlier, request a resume. Changing capture requires a running app. Previous recordings and notes can be read while the app is stopped. Review [deletion boundaries](../SECURITY.md) before using `forget`.

## Settings and locations

Open **Settings** or use `config show` and `config set KEY VALUE`. The default configuration lives in `~/Library/Application Support/agent-listen/config.toml`. It is created on first launch. Typical values for an English-speaking Mac follow.

```toml
schema_version = 1
language = "system"
locale = "en-US"
transcription = true
sources = ["microphone"]
retention_days = 7
max_gb = 10
model = "gpt-6.3-astra"

[paths]
data_dir = ""
recordings_dir = ""
drafts_dir = ""
snapshots_dir = ""
notes_dir = ""
speakers_dir = ""
cache_dir = ""
```

`language` accepts `system`, `en` or `ja`. Speech uses one explicit `locale` such as `ja-JP`. Listening notes use the spoken language and answers follow the question. Retention accepts 1–3,650 days and 1–10,000 decimal GB.

The base directory contains `recordings`, `drafts`, `snapshots`, `notes` and `speakers`. State and the socket stay under Application Support. The cache defaults to `~/Library/Caches/agent-listen`. Each nonempty directory setting overrides its default. The directories must be distinct, absolute private folders owned by you. A leading `~/` is supported. The app creates missing folders with mode `0700`. For an existing notebook or Git repository, choose a dedicated private subfolder for notes.

```sh
agent-listen config set locale ja-JP
agent-listen config set paths.notes_dir "$HOME/PrivateNotes/Meetings"
agent-listen config set paths.notes_dir ""
```

**A path change switches locations and leaves old files untouched.** History at the old location is no longer searched or aged out there. To move history, quit the app and back up the entire store. Copy complete directories with their private permissions and verify playback before removing any original. Avoid partially moving a database or mixing stores.

For development, use `AGENT_LISTEN_HOME` to isolate config, state, data and cache. `AGENT_LISTEN_CONFIG` selects a config file. Without these overrides, `~/.config/agent-listen/config.toml` is a fallback when the Application Support config is absent. `AGENT_LISTEN_DATA_DIR` replaces the configured data tree. Per-store variables such as `AGENT_LISTEN_NOTES_DIR` and `AGENT_LISTEN_CACHE_DIR` take highest priority. The app and CLI must share overrides. Setting a shell variable does not reconfigure an already running app. `AGENT_LISTEN_CODEX_BIN` selects an explicit Codex executable.

## Troubleshooting

- **No local results** — Confirm the recorder is running, inspect the configured sources and wait for a finalized chunk. Check `activity` before treating empty drafts as evidence.
- **Waiting for app audio** — Confirm the selected app is running and producing audio. Use `sources discover` and check microphone and system audio access in macOS System Settings. If access was previously denied, re-enable Agent Listen under **System Settings → Privacy & Security** (Microphone, Screen & System Audio Recording, and Speech Recognition) and reopen or resume capture. A muted or inaccessible source can still produce zeros.
- **Draft backlog** — Check the speech locale, Apple language assets and storage. Retry failed jobs after correcting the problem. Audio remains usable independently.
- **Delegation failed** — `doctor` checks whether `codex` exists on `PATH`, not authentication or model entitlement. Check `codex --version`, sign-in, `config.model` access and permission-profile support. A worker must be allowed to start from the calling harness. A model or event format that does not supply verifiable reads will fail the check. Do not grant unrestricted permissions to make listening work.
- **Skill missing** — Check `doctor` and `skill status --target TARGET`. `matches_build` compares the bundled instructions and references. Reinstall from `/Applications/AgentListen.app` using `skill update --target TARGET`. An unrelated file at the destination is never replaced automatically.

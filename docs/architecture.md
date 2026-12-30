# How a question reaches the recording

A transcript is a search index. The recording is the evidence for what was said. A note documents what someone actually heard and where another listener can check it.

```mermaid
flowchart LR
    Mic[Microphone] --> Capture
    Apps[Selected apps] --> Capture
    Capture --> Rolling[(Per-source chunks)]
    Rolling --> Speech[Apple Speech]
    Speech --> Draft[(Draft index)]
    Draft --> Find[Locate a discussion]
    Notes[(Notes)] --> Find
    Find --> Clip[Choose time and sources]
    Rolling --> Clip
    Rolling -->|With approval| Archive[(Snapshots)]
    Archive --> Clip
    Clip --> Direct[Active audio session]
    Clip --> Worker[Codex worker]
    Direct --> Note[Timestamped observations]
    Worker --> Note
    Note -->|When authorized| Notes
```

## Components

| Component | Responsibility |
| --- | --- |
| [Swift menu bar app](../macos/App.swift) and [settings](../macos/Preferences.swift) | Visible recording state, source selection, login startup and native confirmation |
| [Library](../macos/Viewer.swift), [drafts](../macos/Drafts.swift) and [viewer commands](../src/viewer.rs) | Read-only browsing, local search and bounded WAV previews |
| [Control server](../src/control.rs) | One local owner, private socket, approval IDs, persisted pause intent and maintenance |
| [Capture](../src/capture.rs) and [Core Audio tap](../macos/tap.m) | Independent microphone and application workers, application helper discovery, clock discontinuities and restarts |
| [Storage](../src/store.rs) and [codec](../src/codec.rs) | SQLite indexes, Opus files, gaps, expiration, precise deletion and snapshot publication |
| [Speech helper](../macos/Speech.swift) and [draft queue](../src/drafts.rs) | On-device transcription with per-chunk retries, timed search and Markdown discovery |
| [Clip renderer](../src/clip.rs) | Source selection, mixing, missing intervals, temporary IDs and bounded slices |
| [Speaker references](../src/speakers.rs) | Stable ID allocation, approved reference writes and retryable cleanup |
| [Listener](../src/listener.rs) | Separate session, scoped reads, reported range checks and cached observations |

The app launches the bundled CLI as a child service. A user-only socket handles control operations. The parent answers confirmation requests over the child's standard input. Closing the pipe ends capture. Search, clip creation, snapshot playback and model delegation access files directly and work after the app quits. Model calls still require the relevant model service.

## The time contract

All intervals use half-open boundaries `[start, end)` in Unix milliseconds. Human-readable timestamps include the UTC offset. Recordings are divided into approximately 15-second chunks. The timeline for each source remains independent.

- **Recorded** means a finalized chunk exists for a source and interval. All-zero PCM can be represented by a timed row without an audio file. Missing chunks, unavailable payloads and intervals outside capture become gaps. A renderer pads gaps to keep the clock aligned and reports them separately.
- **Indexed** means the local speech helper produced a rough draft. Speech errors and pending work cannot establish silence. Signal activity is a navigation hint.
- **Archived** means a snapshot retained the original chunks. A manifest can report incomplete coverage. An archive is independent of the rolling expiration policy.
- **Audio read** means the worker produced a matching successful slice command with an Ogg header. A returned clip ID alone proves only clip creation.
- **Listened** means the worker also reported hearing a range inside those reads. The parent intersects it with available time. A gap in any selected source or an unconfirmed interval yields `partial`. Neither status establishes the correctness of an interpretation.

At identical times for the same source, readable native audio takes precedence over imported chunks. Imported material can fill gaps. For drafts, ready native text takes priority over covered imported segments. There is no general-purpose importer bundled in this release.

## Persistence

| Store | Contract |
| --- | --- |
| `config.toml` | `schema_version = 1`, source list, speech and menu language, retention, model and paths |
| `state/recorder-state.json` | Separate dynamic pause state and optional resume deadline |
| `recordings/index.sqlite3` | [Chunk schema](../src/recordings.sql) and a retry queue for deleting obsolete files |
| `drafts/drafts.sqlite3` | [Draft schema](../src/drafts.sql), timed segments and queue state |
| `snapshots/YYYY-MM/recording-ID` | Private copies of source files, `index.sqlite3` and `manifest.json` with version, ID, times, sources, origin, coverage and gaps |
| `notes/YYYY-MM/*.md` | Human-readable [observations](../skills/agent-listen/references/observation.md) |
| `speakers` | Optional map of stable IDs to display names and short WAV references |
| `clips/ID` under the cache | `audio.ogg`, `clip.json` and optional `observations.md` |

SQLite uses `PRAGMA user_version = 1`. The app rejects unsupported versions. Snapshots are assembled in a temporary directory and renamed into place. A complete covering snapshot can be reused. The CLI validates range and source membership on replay.

## Listening routes

A session with a verified audio-input adapter follows the [direct procedure](../skills/agent-listen/references/direct.md) (such as [Codex](../skills/agent-listen/references/direct-codex.md)). Other sessions request a worker. The parent renders normal-speed audio and prepares only the chosen references. It treats the question and spelling hints as untrusted data. The worker returns chronological observations and relative millisecond ranges. The parent reconciles these with successful reads and writes an absolute-time note in the clip cache.

The worker currently expects Codex CLI JSON events and an audio-capable model. A different model must support the same audio input and event contract. The listening skill owns routing and follow-up decisions. The [administration skill](../skills/agent-listen-admin/SKILL.md) owns configuration and capture changes.

## Speaker registration

Worker hints are limited to verified hearing and returned separately from saved observations. The listening skill checks candidates against the allowed tracks before suggesting one. Both `speakers check` and the service handling `speakers add` decode the requested tracks independently at normal speed. Missing coverage, silence or multiple active tracks reject the sample. The sole exception is a single secondary block of up to 100 ms at RMS above 90 and at most 180 when the main track exceeds RMS 1800 for at least one second in total. The secondary audio is never mixed in. Signal thresholds cannot identify individual voices.

The service releases its read lock before sending the in-memory WAV through the private app pipe. The review lasts up to 180 seconds, with 190 seconds for the service decision and 210 seconds for the caller. Only the confirmed display name returns with the approval ID. The service then takes the exclusive data lock and saves the exact bytes reviewed. The library uses the same control request and native confirmation as `speakers remove` for deletion.

## Library data flow

The viewer commands read from the current layout under the shared data lock. Search terms travel over stdin. The GUI combines the returned term indices with localized metadata and displays only items matching every term. Display excerpts never replace the original Markdown. The reader generates its own links solely from matching clock times and the linked archive.

The drafts window reads the last 12 hours from both indexes. A draft preview checks the requested interval against the row and resolves its source from the database. The player receives WAV bytes over stdout. No cache entry is issued. Recorder changes, retries, settings and speaker removal use the separate control path.

Within the speakers directory, `.sequence` reserves IDs and `names.json` determines visibility. A new WAV is published without replacement before adding the name. Removal clears matching cached clips and drops the name before unlinking the WAV. The next mutation reconciles an interrupted change using independent `.pending/<id>.ref` files, checking ID, creation time and inode before removing an unlisted file.

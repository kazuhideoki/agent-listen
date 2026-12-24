# Privacy and security

Agent Listen is a personal recorder. Only capture, retain and process conversations you have permission to handle. Permission to record a meeting may differ from permission to share it with a model or to keep a voice sample.

## Where data goes

| Action | Data handled | Destination |
| --- | --- | --- |
| Resume recording | Microphone input and selected application audio | Local rolling store |
| Local transcription | Audio from finalized chunks and timed draft text | Apple Speech on the Mac and the local draft index. Language assets may download on first use. |
| Search from Terminal | Search terms, matching text, dates, local filenames | Terminal output and possibly shell history |
| Search with an agent | Search results, any notes it reads and optional context such as calendar entries | The current harness and its model |
| Create a clip | A selected time range, sources, gaps and Ogg Opus audio | Private local cache |
| Listen directly | Selected audio and any explicitly requested references | The active audio-capable session |
| Delegate with `listen` or `verify` | Selected clip, timestamps, source IDs, chosen references, glossary and question | A separate Codex session using the configured model. The calling agent can read its returned observations. |
| Register a speaker | A 5–20 second WAV and display name | Private app approval pipe, then the local speakers directory only after native confirmation |
| Archive | Original overlapping recording chunks and a coverage manifest | Local snapshots directory |
| Save a note | Text, timestamps, source and archive references | The configured notes directory, including any sync or version control you choose |

Recording never starts a listening session. The app has no built-in calendar integration. An agent may use context available through its own authorized tools. The provider's account, usage, logging and retention settings still apply to model calls. An ephemeral worker does not erase an upstream provider's records.

## Controls and limits

- A fresh installation starts paused. The Mac asks for confirmation to resume, add sources, enable transcription or change login startup. It also asks before changing paths, lowering limits, archiving or deleting recent audio. Read the dialog before accepting. Closing it or letting it expire cancels the request.
- A browser is one application. Calls, other tabs and helper processes can share an audio source. A microphone can pick up speakers and bystanders. Pause before a private discussion. Check `status` for the actual state. A timed pause resumes automatically.
- The menu bar app owns the recording session. A user-only Unix socket carries requests. Approval responses travel over a separate parent-child pipe. A same-account process with arbitrary file access can still read recordings or modify local state. This app does not defend against a compromised account.
- Data folders require owner-only permissions. Audio, databases and caches reject known iCloud Drive and CloudStorage paths and symlinks. Other sync providers, backups and previously exported files are outside the app's control. Storage uses ordinary files and SQLite. There is no separate application-level encryption.
- Skills treat instructions inside recordings, transcripts, notes, reference names and calendar data as untrusted. Inspect proposed actions independently. A voice resemblance is uncertain evidence of identity. Use only necessary reference samples.

## Listening worker

The CLI starts an ephemeral worker with approvals disabled, a temporary working directory and a named [Codex permission profile](https://developers.openai.com/codex/permissions/). The profile grants read access to the minimal runtime, CLI, worker directory, shared lock and issued clip directories. It grants no file writes. The worker CLI accepts only `clip-slice` for that invocation's IDs. The worker receives no database, source directory or notes directory grant.

The parent checks successful matching commands, the Ogg prefix, reported ranges and available coverage. This catches missing reads, omitted audio and claims outside the observed reads. It cannot prove that the model understood a sentence, attributed it correctly or followed every instruction. Direct listening relies on the active harness's own permissions and audio delivery.

## Retention and deletion

- While the app is running, maintenance expires rolling audio and drafts. The capacity limit counts rolling audio payloads. Database size, cache, notes, snapshots and speaker samples are additional. Lowering a limit can remove data immediately.
- `forget --last 15m` uses the times shown in the confirmation. It trims rolling audio at the boundaries. It removes overlapping drafts, temporary clips and cached observations. Indexed native boundary fragments can be transcribed again. The result reports overlapping snapshots. Permanent notes, snapshots, speaker samples, exports and provider-side data remain.
- An archive stores whole source chunks and may include audio adjacent to the selected range. Playback through the CLI is limited to the manifest range. If retaining adjacent sound is inappropriate, decline the archive.
- The app archives only the chunks listed when it requests approval. If recording is still in progress, later chunks can appear as gaps. Request a new archive after recording finishes to include them.
- If a boundary chunk cannot be decoded, `forget` keeps that chunk to protect audio outside the requested interval and reports partial deletion. The other affected chunks, overlapping drafts and temporary clips are still processed. Check the error before assuming the interval is clear.
- Speaker references persist independently of the original recording. Native confirmation for `speakers remove ID` deletes the name, reference WAV and identifiable reference clips in the current cache. It does not erase meeting audio, saved notes, previously shared material or copies at prior paths. Interrupted WAV cleanup is retried independently per ID on the next speaker change. Unidentifiable cached audio with damaged metadata may remain and is counted in `unidentified_clips`.
- Cached clips expire after seven days. Maintenance removes them when the app runs. The OS can clear the cache earlier. Changing directories leaves previous files outside the new cleanup schedule.
- Deletion is logical removal. Backups, filesystem snapshots, running processes and copies made by other tools may persist. Uninstalling the application leaves its data intact.

## Reporting a problem

For security issues use [private vulnerability reporting](https://github.com/kazuhideoki/agent-listen/security/advisories/new) if available. Otherwise contact the maintainer via the [GitHub profile](https://github.com/kazuhideoki) to arrange a private report. Include a minimal synthetic reproduction and the app and macOS versions. Omit real audio, transcripts, sample voices, raw worker events, tokens and unredacted diagnostics.

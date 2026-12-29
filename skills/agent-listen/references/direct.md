# Direct audio

## Choose a procedure

Use direct listening only when the active session can deliver `clip-slice` output (mono Opus in `audio/ogg`) to the model as audio and detect omitted or truncated input. Use a verified procedure for the session. Currently the only documented one is [Codex](direct-codex.md).

If no procedure fits or the model lacks audio input, follow the [delegation rules](../SKILL.md#2-verify-against-audio). Never print Base64, read internal cache files directly, or create unmanaged copies in temporary or workspace files. Those copies would survive `forget` and cache expiry.

## Select and listen

Run `agent-listen clip START END --source SOURCE` for up to 20 minutes. Repeat `--source` for selected tracks. Add `--snapshot YYYY-MM/recording-ID` or `--direct` as needed. Inspect `requested_range`, `duration_ms`, `available` and per-source `gaps`. Use only CLI-issued 32-character hex `clip_id` values.

- At `1x`, send sequential 2–3 minute slices via `clip-slice` (at most 180000 ms each). Use playback offsets relative to the clip start and shorten the last slice to fit.
- Use `--speed 1.25` or `--speed 1.5` only to scan for topics. Multiply playback offsets by speed to recover source time. Render a fresh 30–90 second clip at `1x` to verify names, numbers, negations and decisions.
- For authorized voice references, run `agent-listen speakers clip ID` and deliver that clip separately using the same procedure.

Track `listened_ranges` in source time for audio actually heard. Clip creation, exit code zero and valid bytes alone do not establish delivery. Exclude missing audio, preserve track gaps even when another track is audible, and report unverified intervals and limitations. Never infer silence from a gap.

## Delivery errors

- **Size limit or truncation** — Retry the affected interval as shorter audio-only slices (e.g. 60–120 seconds). If delivery remains uncertain, leave it unverified.
- **Sandbox or file permissions** — Request host access for the trusted CLI and local store. Never delegate to bypass a permission prompt.
- **Unsupported audio input** — Delegate only within the user's authorized scope and route. If a route change needs permission, ask first.

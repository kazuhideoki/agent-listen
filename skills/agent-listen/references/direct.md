# Direct Audio in Codex

Use this procedure when the active session provides `functions.exec` with `audio(...)`. Staying in the current session keeps full task context and avoids spawning a separate worker.

## 1. Create and Inspect the Clip

Run `agent-listen clip START END --source SOURCE` (repeat `--source` for multiple tracks; add `--snapshot YYYY-MM/recording-ID` or `--direct` as needed). Inspect `clip_id`, `requested_range`, `duration_ms`, `available`, and `gaps` in the JSON output. Only 32-character hex `clip_id` values issued by the CLI are valid.

- **Sustained listening**: Keep each clip at `1x` and feed sequential **2–3 minute** slices (`duration <= 180000` ms per `functions.exec` call) so fine details are not lost.
- **Overview then `1x` recheck**: Use `--speed 1.25` or `--speed 1.5` only to scan where topics shift. Multiply playback offsets by `speed` to recover source time, then render a fresh `1x` clip (typically 30–90 seconds) to verify numbers, names, negations, and decisions.
- **Speaker samples**: When authorized, run `agent-listen speakers clip ID` and load the returned `clip_id` with the same `clip-slice` pattern below.

## 2. Load Audio Slice into the Session

In `functions.exec`, set `id`, `start` (offset in ms relative to the clip start), and `duration` (ms, staying within `duration_ms`). Use the same trusted `agent-listen` binary path that created the clip. **Never print the Base64 payload to tool text output.**

```js
const id = "REPLACE_WITH_CLIP_ID", start = 0, duration = 60000
if (!/^[0-9a-f]{32}$/.test(id)) exit()
const cli = "/Applications/AgentListen.app/Contents/MacOS/agent-listen"
const cmd = cli + " clip-slice " + id + " --offset-ms " + start + " --duration-ms " + duration + " --base64"
let r = await tools.exec_command({cmd, login: false, max_output_tokens: 1800000, yield_time_ms: 30000})
let data = r.output
while (r.session_id) {
  r = await tools.write_stdin({session_id: r.session_id, chars: "", max_output_tokens: 1800000, yield_time_ms: 30000})
  data += r.output
}
data = data.replace(/\s/g, "")
if (r.exit_code === 0 && /^T2dnUw[A-Za-z0-9+/]*={0,2}$/.test(data) && data.length % 4 === 0)
  audio({type: "audio", mimeType: "audio/ogg", data})
else text({error: "Audio read failed or truncated. Check access or try a shorter slice.", exit_code: r.exit_code})
```

## 3. Handle Delivery Errors

- **Omitted for size** (`[omitted ... audio items ...]`): Retry sending audio alone and shorten `duration` (e.g., 60–120 seconds).
- **Sandbox or file permission failure**: Request host access for the trusted CLI and local store. Do **not** switch to delegated `listen`/`verify` to work around a permission prompt.
- **Model lacks audio input** (explicit `audio content omitted because you do not support audio input`): Switch to delegated `agent-listen listen` or `agent-listen verify`. Use only recordings the user authorized.

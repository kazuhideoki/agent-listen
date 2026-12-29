# Direct audio in Codex

Follow the [common listening rules](direct.md). Use this procedure when the session provides `functions.exec` with `audio(...)` and the model accepts audio.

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

Check the tool result after each call. Treat `[omitted ... audio items ...]` as a size error and `audio content omitted because you do not support audio input` as unsupported input. Follow [delivery errors](direct.md#delivery-errors) for retries and route changes.

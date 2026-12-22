# Direct audio in Codex

Run `agent-listen clip START END --source SOURCE` with any required additional sources, snapshot or direct flag. Inspect the returned clip_id, requested_range, gaps and duration_ms. Only identifiers issued by the CLI are valid. Use the same pattern for a speaker reference clip. Split into sequential 2–4 minute slices for sustained listening. Use `--speed 1.25` or `--speed 1.5` only for an overview. Translate offsets back to source time and obtain a fresh 1x clip to verify critical moments.

In functions.exec, replace the ID and millisecond offsets with values inside the issued clip. The example uses the standard app path. For a custom installation, use the same trusted CLI you used to create the clip. Never print the Base64 payload.

```js
const id = "REPLACE_WITH_CLIP_ID", start = 0, duration = 60000
if (!/^[0-9a-f]{32}$/.test(id)) exit()
const cli = "/Applications/AgentListen.app/Contents/MacOS/agent-listen"
const cmd = cli + " clip-slice " + id + " --offset-ms " + start + " --duration-ms " + duration + " --base64"
let r = await tools.exec_command({cmd, login:false, max_output_tokens: 1800000, yield_time_ms: 30000})
let data = r.output
while (r.session_id) {
  r = await tools.write_stdin({session_id:r.session_id,chars:"",max_output_tokens:1800000,yield_time_ms:30000})
  data += r.output
}
data = data.replace(/\s/g,"")
if (r.exit_code===0 && /^T2dnUw[A-Za-z0-9+/]*={0,2}$/.test(data) && data.length%4===0)
  audio({type:"audio",mimeType:"audio/ogg",data})
else text({error:"Audio read failed or truncated. Check access or try a shorter slice.", exit_code:r.exit_code})
```

If the tool omits audio due to size, retry audio alone and reduce the interval. Treat an explicit audio-input-unsupported response as a reason for delegation. Do not delegate because of file permissions. Use only authorized recordings.

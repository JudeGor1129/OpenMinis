# HTTP Sandbox

**Type:** computer provider · **`static id`:** `com.example.http-sandbox`

## What it shows

How to turn a sandbox service that has **no SSH** into a Minis computer. The service only needs a
small HTTP API:

| Request | Answer |
|---|---|
| `GET {url}/health` | `200` with JSON (`{"full": true}` means no capacity right now) |
| `POST {url}/exec` with `{"id","command","env","timeout"}` | one JSON object per line: `{"output":"…"}` … then `{"exitCode":0}` |
| `POST {url}/kill` with `{"id"}` | `200` |

The file shows:

- `exec(req, ctx)` streaming stdout as it arrives and ending with the real exit code;
- `connect(ctx)`: a readiness check before the first command, and `host.notStarted(...)` when the
  service is out of capacity (the app may retry or use another computer);
- stopping a command on the service when `ctx.signal` aborts (the user pressed Stop, or the time ran out);
- `static prestart = false`: a chat opening does not wake a sandbox that may be billed by time;
- `static capabilities` saying honestly that the sandbox cannot reach the phone.

## Use it

In the app (iOS preview): Settings → Computers → **+** → **Add a Custom Computer Provider**, install
this file, then add a computer that uses it and fill in **Service URL** and **API Key**.

With `minis-config`:

```sh
minis-config add computerProviders '{"url":"https://raw.githubusercontent.com/OpenMinis/MinisProviders/main/computer-providers/http-sandbox/provider.js"}'
minis-config add computers '{"provider":"com.example.http-sandbox","name":"Sandbox","config":{"url":"https://sandbox.example.com","key":"$$SANDBOX_KEY"}}'
minis-config set computers.<id>.test true
minis-config set computers.<id>.run '{"command":"uname -a"}'
```

## Notes

- The example speaks the simple contract above. Point it at your own service by changing the three
  paths and the JSON keys in `connect` and `exec` — usually a dozen lines.
- A computer provider file is JavaScript that sees every command the chat runs. Read one before
  installing it, and never put a real key in the file: use a `secret` field (or `$$ENV_VAR`).
- `persistentDisk`, `background` and `stop` are declarations: set them to what your service really
  does so the model is not told something false. This example assumes the sandbox keeps its disk
  between commands.
- If your service keeps a sandbox alive and bills for it, add `async suspend(ctx)` (pause it before
  the connection is dropped after 15 idle minutes) or `async remove(ctx)` (delete it when the user
  deletes the computer).
- To make the computer the default for new chats, pass `"makeDefault": true` to `add computers`.

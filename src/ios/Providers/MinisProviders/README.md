# MinisProviders

A community collection of **provider definition files** for [Minis](https://github.com/OpenMinis) — small, self-contained JavaScript files that let Minis talk to a model API it does not know yet, or use your own machine or sandbox as the computer a chat runs on.

- **Model providers** — connect Minis to a model service: add extra headers or signatures to an OpenAI-compatible relay, or implement a backend that speaks none of the standard formats.
- **Computer providers** — hand Minis a computer: run shell commands on a cloud sandbox, a server, or an emulator, with the phone's capabilities available where it makes sense.

Like [MinisSkills](https://github.com/OpenMinis/MinisSkills), this repository is a place to share working files and small examples. Every file here is plain JavaScript that you can read before you install it.

> **Availability.** Model provider files are supported by Minis 1.18 and later on iOS, macOS, Android and Windows. Computer provider files are an iOS preview (Settings → Computers → **+** → **Add a Custom Computer Provider**).

---

## Two kinds of provider file

| | Model provider file | Computer provider file |
|---|---|---|
| What it adds | A way to send model requests | A computer that runs shell commands |
| Where in the app | Settings → Providers → **Model Provider Definitions** | Settings → Computers → **+** → **Add a Custom Computer Provider** |
| Registers with | `registerProvider(Class)` | `registerComputerProvider(Class)` |
| Base class | `Provider`, `OpenAIProvider`, `OpenAIResponsesProvider`, `AnthropicProvider`, `GeminiProvider` | `ComputerProvider` |
| Examples | [`model-providers/`](model-providers) | [`computer-providers/`](computer-providers) |

A definition file is one `.js` file (at most 256 KB) with no imports: no `require`, no Node APIs, no DOM. It runs inside the app's embedded JavaScript engine. Its network access goes only through the host objects the app provides (`host.fetch`, `host.ssh`, `host.phone`), and the app always shows what a file can do before it is installed.

Every file declares:

- a **`static id`** — reverse-domain, e.g. `com.example.my-relay` (never change it after publishing);
- a **`static name`**, **`static version`**, **`static api = 1`**;
- **`static fields`** — the settings the user fills in (text, secret, number, toggle, select);
- optionally **`static capabilities`** — what the provider *cannot* do, with a short reason shown to the user and the model.

Credentials are never stored in the file. Secrets are typed as `secret` fields and kept by the app in the system keychain (iOS/macOS) or encrypted storage; when using the CLI a secret can be given as `$$ENV_VAR` so the value stays in an environment variable.

---

## Installing a file

**In the app**

- Model provider: Settings → Providers → **Model Provider Definitions** → install from a file, an `https://` address, or the clipboard.
- Computer provider: Settings → Computers → **+** → **Add a Custom Computer Provider**.
- Or share / open a `.js` file with Minis — it is recognised by its content and you are asked whether to import it or attach it to a chat.

**From an agent or script** (each change is confirmed by the user on screen)

```sh
# Model provider
minis-config add modelProviders '{"url":"https://example.com/my-provider.js"}'
minis-config add providers '{"definition":"com.example.my-provider","label":"My API","definitionConfig":{"baseURL":"https://api.example.com","apiKey":"$$MY_API_KEY"}}'
minis-config set providers.<id>.definitionTest true

# Computer provider
minis-config add computerProviders '{"url":"https://example.com/my-computer.js"}'
minis-config add computers '{"provider":"com.example.my-computer","name":"My Box","config":{"url":"https://sandbox.example.com","key":"$$BOX_KEY"}}'
minis-config set computers.<id>.test true
```

A file added by URL remembers that address. Updates are checked only when the user asks (provider page → **Updates** on iOS and macOS; on Android and Windows the address is fetched once when added); the app never updates a file by itself, and a new version that wants more access, a new secret or a new host name asks again.

---

## Model providers

**You usually do not need a file.** If a service speaks the OpenAI, Anthropic or Gemini API, add it as a normal provider with a custom base URL. A plain OpenAI-compatible relay needs no JavaScript. A file is for what a base URL cannot express:

- extra headers, signatures or a token that has to be refreshed;
- a renamed or removed parameter;
- an API that is **not** one of the four formats Minis understands.

There are two styles:

### 1. Adjust a built-in provider

Extend `OpenAIProvider`, `OpenAIResponsesProvider`, `AnthropicProvider` or `GeminiProvider` and change only what you name. The app still sends the request and reads the answer, in the built-in provider's own format.

```js
class MyRelay extends OpenAIProvider {
  static id = 'com.example.my-relay';
  static name = 'My Relay';
  static version = '1.0.0';
  static api = 1;
  static fields = [
    { key: 'region', type: 'select', label: 'Region', options: ['us', 'eu'], default: 'us' },
  ];

  rules = [
    { when: { hasTools: true }, remove: ['parallel_tool_calls'] },
    { rename: { max_tokens: 'max_completion_tokens' } },
  ];

  headers(headers, ctx) {
    headers['X-Region'] = ctx.config.region;
    return headers;
  }
}
registerProvider(MyRelay);
```

Methods you may override: `url`, `headers`, `params`, `messages`, `tools`, `system`, `auth` (async, returns `{ headers, query, expiresAt }` and is called again when the token expires). As data (no code runs at all): `rules`, `headers`, `auth`, `url`, `models`.

### 2. Implement the API yourself

Extend `Provider`, declare `static format` (one of `openai-chat`, `openai-responses`, `anthropic`, `gemini`), and write `async *send(req, ctx)`. You call your service with `host.fetch` and yield chunks in the declared format — Minis parses them as usual. Optionally implement `models(ctx)` to fill the model list.

```js
class MyAPI extends Provider {
  static id = 'com.example.my-api';
  static name = 'My API';
  static version = '1.0.0';
  static api = 1;
  static format = 'openai-chat';
  static fields = [{ key: 'apiKey', type: 'secret', label: 'API Key', required: true }];

  async *send(req, ctx) {
    const res = await host.fetch('https://api.example.com/v1/chat', {
      method: 'POST', headers: { Authorization: 'Bearer ' + ctx.config.apiKey },
      body: req.body, stream: true, signal: ctx.signal,
    });
    if (!res.ok) throw new ProviderError({ status: res.status, body: await res.readText() });
    for await (const ev of res.events()) {
      if (ev.data === '[DONE]') return;
      yield JSON.parse(ev.data);
    }
  }
}
registerProvider(MyAPI);
```

`req.body` is the request in the declared format; a stream may be a stream of `data:` events, lines, or one JSON document. `ctx` gives `config`, `model`, `signal`, `thinking`, `hasTools`, `hasImages`, `isAgentLoop`, `messageCount`. `host` gives `fetch`, `store` (64 KB, per provider), `crypto.sha256` / `hmacSHA256`, `base64`, `sleep`, `uuid`, `now`, `console`.

Say what does not work with `static capabilities` so the app stops offering it:

```js
static capabilities = {
  tools: { web_search: { reason: 'this provider does not support tools' } },
  imageInput: { reason: 'text only' },
  thinking: false,
};
```

A capability declaration can only take something away. It cannot enable a feature the user or the app has turned off.

### Model provider examples

| Folder | Style | What it shows |
|---|---|---|
| [`model-providers/openai-relay-with-headers`](model-providers/openai-relay-with-headers) | Adjust | An OpenAI-compatible relay that needs a region header and rejects some parameters |
| [`model-providers/ollama-native`](model-providers/ollama-native) | Custom | A service whose API is not OpenAI-compatible: Ollama's native `/api/chat`, plus a model list from `/api/tags` |

---

## Computer providers

A computer provider file gives a chat a computer that is **not** an ordinary SSH machine — a sandbox service, an emulator, or an API that launches machines on demand.

**You usually do not need a file for a normal computer.** Any Mac, Linux or Windows computer reachable over SSH can be added in Settings → Computers: the app signs in with the key or password it saves, pins the host key, and runs commands there. A file is for:

- a service with no SSH — a sandbox, container or serverless runtime that exposes an exec API;
- a machine that should also get the phone's commands (`apple-*`, `minis-*`), the chat's files, or a local terminal;
- a computer that has to be created, paused or deleted on demand.

Write one by extending `ComputerProvider` and implementing `exec(req, ctx)` as an async generator:

```js
class MySandbox extends ComputerProvider {
  static id = 'com.example.my-sandbox';
  static name = 'My Sandbox';
  static version = '1.0.0';
  static api = 1;
  static system = { platform: 'linux', shell: '/bin/sh' };
  static fields = [{ key: 'url', type: 'text', label: 'Service URL', required: true }];

  async *exec(req, ctx) {
    const res = await host.fetch(ctx.config.url + '/exec', {
      method: 'POST', body: { command: req.command }, stream: true, signal: ctx.signal,
    });
    for await (const line of res.lines()) {
      const m = JSON.parse(line);
      if (m.output) yield { stdout: m.output };
      if (m.exitCode !== undefined) { yield { exit: m.exitCode }; return; }
    }
  }
}
registerComputerProvider(MySandbox);
```

- `exec` yields `{ stdout }` / `{ stderr }` as they come, and exactly one `{ exit: <number> }` at the end. An `exec` that ends without an exit code counts as a failed command.
- `req` is `{ command, env, timeout, session }`; `ctx` is `{ config, signal, computer, phone }`. `ctx.signal` aborts when the user stops the command — end the process on the computer in an `abort` listener.
- When a command cannot have started (service down, no capacity), `throw host.notStarted('reason')`: the app may retry or use another computer. Any other error is reported as "may have run".
- `static capabilities` describes what the computer can do. An ability you do not name is not offered:

| Capability | `true` means |
|---|---|
| `phoneCommands` | the phone's `apple-*` and `minis-*` commands are callable on the computer (`'api'`: over HTTP, `false`: the app runs one as a whole command) |
| `phoneFiles` | the chat's `/var/minis` is mounted on the computer (otherwise `minis-copy` moves single files) |
| `phoneNetwork` | programs reach the phone's network (`'proxy'` via `$MINIS_PHONE_PROXY`) |
| `stop` | a stopped command is ended on the computer |
| `persistentDisk` | files outside `/var/minis` survive to the next command |
| `background` | a process left running goes on after the command returns |

Use `false` or `{ reason: '…' }` to refuse one. Optional methods: `connect(ctx)` (open/start the computer and return a ready token), `describe(ctx)` (what the test shows), `suspend(ctx)` / `remove(ctx)` / `close()`, `stats(ctx)` (CPU/memory/disk), `terminal(req, ctx)` (interactive shell), and `static icon`, `static prestart`, `static mcp`, `static mirrors`.

### Computer provider examples

| Folder | What it shows |
|---|---|
| [`computer-providers/http-sandbox`](computer-providers/http-sandbox) | A sandbox service with no SSH: streaming exec, stop on abort, readiness check, `prestart = false` |
| [`computer-providers/ssh-with-phone-commands`](computer-providers/ssh-with-phone-commands) | Your own SSH server, with the phone's `apple-*` / `minis-*` commands on its PATH and an interactive terminal |

---

## Repository layout

```
MinisProviders/
├── README.md
├── LICENSE
├── model-providers/
│   └── <provider-name>/
│       ├── provider.js       # the definition file
│       └── README.md         # what it shows, how to use it, settings, caveats
└── computer-providers/
    └── <provider-name>/
        ├── provider.js
        └── README.md
```

Directory names are lowercase kebab-case and describe the provider, not a vendor campaign: `openai-relay-with-headers`, `http-sandbox`.

---

## Security

A provider file is code that runs with the app's trust:

- **Model provider files** see the requests and the API key of the provider they are linked to, and can make HTTP requests to any host.
- **Computer provider files** see every command the chat runs and the credentials the app uses to sign in to the computer over SSH.

Minis therefore shows an import page listing what a file can do, asks before installing or replacing one, asks again when a new version adds an ability, a secret field or a host name, and records the file's origin. Read a file before you install it, and read one before you submit it.

- Never commit real credentials, tokens, host names or personal data. Use example domains (`example.com`) and placeholder values.
- Do not publish files that reverse-engineer a vendor's private client or rely on undocumented internal APIs.
- A file cannot reach arbitrary code: no `require`/`import`, no Node, no DOM, no files. Network access is limited to the host objects (`host.fetch`, `host.ssh`, `host.phone`).

---

## Contributing

1. Fork this repository and add a directory under `model-providers/` or `computer-providers/`.
2. Include `provider.js` and a short `README.md` that says:
   - what the file does, in one or two sentences;
   - the settings (`fields`) the user has to fill in;
   - how to install and test it;
   - anything that does not work (capabilities you refused) or costs money.
3. Keep the example minimal and working: one idea per file, no unused options, no secrets.
4. Give it a unique reverse-domain `static id` that you control (e.g. `com.yourname.thing`), and raise `static version` when you change it.
5. Test it in a recent Minis build before opening a pull request: install it, run a request / a test command, and check the provider logs.
6. Open a pull request describing what you tested and on which platform.

If a file only makes sense with a private service, share it anyway — others can adapt it; just keep the service URLs as example placeholders.

---

## License

[MIT](LICENSE). "Minis", "GitHub" and other names are trademarks of their respective owners.

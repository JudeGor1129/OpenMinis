# OpenAI-compatible relay with extra headers

**Type:** model provider · **Style:** adjust a built-in provider · **`static id`:** `com.example.openai-relay`

## What it shows

A relay that already speaks the OpenAI API but asks for two things the plain "custom base URL" provider
cannot give it:

- a custom header (`X-Relay-Region`, plus `X-Relay-Strict` when strict tool calls are on);
- a request body with the old parameter renamed (`max_tokens` → `max_completion_tokens`) and
  `parallel_tool_calls` removed whenever tools are sent.

The file extends `OpenAIProvider`, so Minis keeps sending the request and keeps parsing the answer.
Only `headers()` and the data `rules` are added. `rules` is plain data — no code runs for it.

## Use it

1. Add the relay as an OpenAI-compatible provider in Minis (Settings → Providers), with its base URL
   and your API key as usual. Do **not** point it at `https://api.openai.com`.
2. Install this file: Settings → Providers → **Model Provider Definitions** → from file, URL or clipboard.
3. Open the provider's page, pick **OpenAI-Compatible Relay** as its definition, and choose the region
   and strict-tool-calls setting.
4. Send a test message (`definitionTest` in `minis-config`).

With `minis-config`:

```sh
minis-config add modelProviders '{"url":"https://raw.githubusercontent.com/OpenMinis/MinisProviders/main/model-providers/openai-relay-with-headers/provider.js"}'
minis-config set providers.<your-provider-id>.definition com.example.openai-relay
minis-config set providers.<your-provider-id>.definitionConfig '{"region":"eu","strictTools":true}'
```

## Notes

- The provider keeps its own API key. This file does not replace authentication.
- Adjust the two `rules` entries to match your relay: most relays accept `max_tokens` and
  `parallel_tool_calls` and need neither rule.
- `when` can also test `model` (glob), `thinking`, `hasImages`, `isAgentLoop` and `config.<field>`.
- Any method you do not override (`url`, `params`, `messages`, `tools`, `system`, `auth`) is left as it is.

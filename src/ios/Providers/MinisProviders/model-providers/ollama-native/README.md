# Ollama (native API)

**Type:** model provider · **Style:** implement the API yourself · **`static id`:** `com.example.ollama`

## What it shows

How to connect Minis to a model service whose API is **not** one of the four formats Minis knows
(`openai-chat`, `openai-responses`, `anthropic`, `gemini`).

The file talks to Ollama's own HTTP API:

- `GET /api/tags` → the model list (`async models(ctx)`);
- `POST /api/chat` with `stream: true` → newline-delimited JSON objects, which the file turns into
  `openai-chat` chunks (`async *send(req, ctx)`).

It also shows both answer shapes: one chunk per event when streaming, and a single complete
response when the request asks for `stream: false`.

## Use it

1. Run Ollama on a machine the phone can reach over the network (for example `192.168.1.10:11434`).
   Ollama's default only listens on `127.0.0.1`; start it with `OLLAMA_HOST=0.0.0.0` to let other
   devices on your LAN connect.
2. Install this file and create a provider from it:

   ```sh
   minis-config add modelProviders '{"url":"https://raw.githubusercontent.com/OpenMinis/MinisProviders/main/model-providers/ollama-native/provider.js"}'
   minis-config add providers '{"definition":"com.example.ollama","label":"Ollama","definitionConfig":{"baseURL":"http://192.168.1.10:11434"}}'
   minis-config set providers.<id>.definitionTest true
   ```

   Or in the app: Settings → Providers → **Model Provider Definitions** → install, then
   **Create a Provider with This Definition**.
3. Set **Ollama URL** to the LAN address of the Ollama machine.

## Notes

- A model provider file cannot reach `127.0.0.1` (the app refuses loopback and link-local
  addresses). Use the LAN address of the machine running Ollama.
- This example forwards plain text chat only: no tool calls, no images, no thinking output. It
  declares those limitations in `static capabilities`, so Minis does not offer them.
- Sampling options (`temperature`, `top_p`, …) are not forwarded by this example; add an `options`
  object in `send` if you need them.
- Generation options such as `num_ctx` are Ollama-specific and can be added to the same body.
- Ollama also exposes an OpenAI-compatible `/v1` endpoint, which works in Minis **without any file**
  (add a normal provider with base URL `http://<host>:11434/v1`). This example exists to show the
  native, non-OpenAI API.

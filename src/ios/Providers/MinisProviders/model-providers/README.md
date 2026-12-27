# Model providers

Provider definition files that change, or replace, the way Minis talks to a model API.

Each folder holds one `provider.js` and a `README.md`. Start with the [top-level README](../README.md#model-providers).

| Folder | Style | What it shows |
|---|---|---|
| [`openai-relay-with-headers`](openai-relay-with-headers) | Adjust a built-in provider | Extra header and request rules for an OpenAI-compatible relay |
| [`ollama-native`](ollama-native) | Implement the API yourself | Ollama's native `/api/chat` and `/api/tags` |

To add one: copy the structure of an example, give it your own reverse-domain `static id`, and
open a pull request.

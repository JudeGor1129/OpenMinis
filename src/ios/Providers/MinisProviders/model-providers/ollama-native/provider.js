// Ollama through its own HTTP API (/api/chat, /api/tags) — not one of the four formats
// Minis understands. This file talks to Ollama and yields chunks in the openai-chat
// format, so Minis' openai-chat parser reads the answer as usual.

class Ollama extends Provider {
  static id = 'com.example.ollama';
  static name = 'Ollama (native API)';
  static version = '1.0.0';
  static api = 1;
  static format = 'openai-chat';

  static fields = [
    {
      key: 'baseURL', type: 'text', label: 'Ollama URL', required: true,
      default: 'http://192.168.1.10:11434',
      help: 'Address of the machine running Ollama, without a trailing slash. '
        + 'A model provider file cannot reach 127.0.0.1: use a LAN address.',
    },
  ];

  // Said to the user and the model, so the app does not offer what this example does not forward.
  static capabilities = {
    tools: { reason: 'this example forwards plain chat only' },
    imageInput: { reason: 'this example forwards text only' },
  };

  async models(ctx) {
    const res = await host.fetch(baseURL(ctx) + '/api/tags', { signal: ctx.signal });
    if (!res.ok) throw new ProviderError({ status: res.status, body: res.text });
    return res.json.models.map(m => ({ id: m.name, name: m.name }));
  }

  async *send(req, ctx) {
    const stream = req.body.stream !== false;
    const res = await host.fetch(baseURL(ctx) + '/api/chat', {
      method: 'POST',
      body: {
        model: req.body.model,
        messages: (req.body.messages || []).map(m => ({ role: m.role, content: textOf(m.content) })),
        stream,
      },
      stream,
      signal: ctx.signal,
    });

    if (!res.ok) {
      throw new ProviderError({ status: res.status, body: stream ? await res.readText() : res.text });
    }

    if (!stream) {
      const answer = res.json;
      yield {
        choices: [{
          index: 0,
          message: { role: 'assistant', content: answer.message ? answer.message.content : '' },
          finish_reason: finishReason(answer.done_reason),
        }],
      };
      return;
    }

    for await (const line of res.lines()) {
      if (!line.trim()) continue;
      const ev = JSON.parse(line);
      if (ev.error) throw new ProviderError({ status: 502, body: String(ev.error) });
      if (ev.message && ev.message.content) {
        yield { choices: [{ index: 0, delta: { content: ev.message.content }, finish_reason: null }] };
      }
      if (ev.done) {
        yield { choices: [{ index: 0, delta: {}, finish_reason: finishReason(ev.done_reason) }] };
        return;
      }
    }
  }
}

function baseURL(ctx) {
  return ctx.config.baseURL.replace(/\/+$/, '');
}

// openai-chat content may be a string or a list of parts; this example forwards text only.
function textOf(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) {
    return content.filter(part => part && part.type === 'text').map(part => part.text).join('');
  }
  return '';
}

function finishReason(reason) {
  return reason === 'length' ? 'length' : 'stop';
}

registerProvider(Ollama);

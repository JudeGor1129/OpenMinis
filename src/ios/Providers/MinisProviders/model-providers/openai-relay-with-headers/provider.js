// An OpenAI-compatible relay that needs one extra header and rejects a few parameters.
//
// It extends OpenAIProvider, so the app's own OpenAI transport still sends every request
// and parses the answer. This file only adjusts the headers and the request body.
// The `rules` below are plain data: a file with no methods never starts the JavaScript engine.

class OpenAICompatibleRelay extends OpenAIProvider {
  static id = 'com.example.openai-relay';
  static name = 'OpenAI-Compatible Relay';
  static version = '1.0.0';
  static api = 1;

  static fields = [
    {
      key: 'region', type: 'select', label: 'Region', options: ['us', 'eu'], default: 'us',
      help: 'Sent as the X-Relay-Region header.',
    },
    {
      key: 'strictTools', type: 'toggle', label: 'Strict tool calls', default: true,
      help: 'Ask the relay to reject unknown tool fields.',
    },
  ];

  // Data rules, applied to every request in this order: rename, remove, default, set.
  rules = [
    { rename: { max_tokens: 'max_completion_tokens' } },           // the relay no longer accepts the old name
    { when: { hasTools: true }, remove: ['parallel_tool_calls'] }, // the relay rejects parallel tool calls
  ];

  headers(headers, ctx) {
    headers['X-Relay-Region'] = ctx.config.region;
    if (ctx.config.strictTools) headers['X-Relay-Strict'] = '1';
    return headers;
  }
}

registerProvider(OpenAICompatibleRelay);

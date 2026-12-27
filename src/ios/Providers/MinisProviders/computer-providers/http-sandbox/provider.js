// A computer provider for a sandbox service that has no SSH: the service exposes an HTTP API.
//
// The service contract used by this example:
//   GET  {url}/health   -> 200 {"ok":true} ; {"ok":false,"full":true} when it has no capacity
//   POST {url}/exec     {"id","command","env","timeout"} -> 200, one JSON object per line:
//                       {"output":"..."} ... then {"exitCode":0}
//   POST {url}/kill     {"id"} -> 200
//
// Adapt the paths and the JSON keys to your own service; the shape of exec() stays the same.

class HttpSandbox extends ComputerProvider {
  static id = 'com.example.http-sandbox';
  static name = 'HTTP Sandbox';
  static version = '1.0.0';
  static api = 1;
  static system = { platform: 'linux', shell: '/bin/sh' };
  static icon = 'cloud';

  // A sandbox is often billed by time: do not wake one just because a chat opened.
  // The first command starts it instead.
  static prestart = false;

  static fields = [
    { key: 'url', type: 'text', label: 'Service URL', required: true, placeholder: 'https://sandbox.example.com' },
    { key: 'key', type: 'secret', label: 'API Key', required: true },
  ];

  static capabilities = {
    phoneCommands: { reason: 'the sandbox cannot reach the phone' },
    phoneFiles: { reason: 'the sandbox has no access to the phone\'s folders' },
    phoneNetwork: false,
    stop: true,
    persistentDisk: true,
    background: false,
  };

  request(ctx, method, path, body, more) {
    return host.fetch(ctx.config.url.replace(/\/+$/, '') + path, Object.assign({
      method,
      headers: { Authorization: 'Bearer ' + ctx.config.key },
      body,
    }, more));
  }

  // Called by exec before the first request, and by the app when it checks the computer.
  async connect(ctx) {
    const res = await this.request(ctx, 'GET', '/health', undefined, { timeout: 15000 });
    if (!res.ok) throw new Error('the sandbox service answered HTTP ' + res.status);
    const health = res.json || {};
    if (health.full) throw host.notStarted('the sandbox is full');
    return true;
  }

  async *exec(req, ctx) {
    await this.connect(ctx);
    const id = host.uuid();

    // The user stopped the command or its time ran out: end its process on the service.
    // This request must not carry the aborted signal.
    ctx.signal.addEventListener('abort', () => {
      this.request(ctx, 'POST', '/kill', { id }, { timeout: 5000 }).catch(() => {});
    });

    const res = await this.request(ctx, 'POST', '/exec', {
      id, command: req.command, env: req.env, timeout: req.timeout,
    }, { stream: true, signal: ctx.signal });

    if (!res.ok) {
      throw new Error('the sandbox service answered HTTP ' + res.status + ': ' + await res.readText());
    }

    for await (const line of res.lines()) {
      if (!line.trim()) continue;
      const m = JSON.parse(line);
      if (m.output) yield { stdout: m.output };
      if (m.exitCode !== undefined) {
        yield { exit: m.exitCode };
        return;
      }
    }
    throw new Error('the sandbox service closed the stream without an exit code');
  }
}

registerComputerProvider(HttpSandbox);

#!/usr/bin/env python3
"""Bounded source/synthetic routing checks; no HTTP, MCP, Swift or device execution."""
from pathlib import Path
import importlib.util
import re
import types
ROOT = Path(__file__).resolve().parents[2]
IOS = ROOT / 'src/ios'
def src(p): return (IOS / p).read_text()
def protocol_errors(t):
    errors = []
    for name in ('OAuthURLProtocol', 'EagerStreamingURLProtocol', 'DualAuthURLProtocol'):
        b = t.split('private final class ' + name + ':', 1)[1].split('override func stopLoading()', 1)[0]
        read = 'let networkTag = mutable.value(forHTTPHeaderField: NetworkSessionFactory.tagHeader) ?? "default"'
        strip = 'mutable.setValue(nil, forHTTPHeaderField: NetworkSessionFactory.tagHeader)'
        send = 'delegate: self, networkTag: networkTag)'
        if not all(x in b for x in (read, strip, send)): errors.append(name)
        elif not b.index(read) < b.index(strip) < b.index(send): errors.append(name)
    return errors
t = src('Providers/Anthropic/OAuthHTTPClient.swift')
assert not protocol_errors(t)
for old in ('mutable.setValue(nil, forHTTPHeaderField: NetworkSessionFactory.tagHeader)', 'delegate: self, networkTag: networkTag)'):
    assert protocol_errors(t.replace(old, '// removed', 1))
for p in (IOS / 'Providers').rglob('*.swift'):
    code = '\n'.join(x for x in p.read_text().splitlines() if not x.lstrip().startswith('//'))
    assert not re.search(r'URLSession\.shared\.(data|bytes)\(', code), p
assert 'NetworkSessionFactory.session("openai-shared", tag: tag' in src('Providers/OpenAI/OpenAIProvider.swift')
assert 'WorkBuddyAPI.makeSession(timeout: 600, tag: networkTag)' in src('Providers/OpenAI/OpenAIProvider.swift')
for name in ('MCPOAuthController', 'MCPOAuthDiscovery'):
    assert 'NetworkSessionFactory.plain(tag: "mcp")' in src('Agent/Session/' + name + '.swift')
spec = importlib.util.spec_from_file_location('routing_fixture', IOS / 'default_mount/usr/local/lib/minis-mcp-cli/transport/http.py')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.httpx = types.SimpleNamespace(__version__='0.28.1')
proxy = 'http://mcp:fixture@127.0.0.1:18080'
assert m.proxy_kwargs('https://remote.invalid', env={}) == {}
for url in ('http://localhost/mcp', 'http://127.0.0.1/mcp', 'http://[::1]/mcp'):
    assert m.proxy_kwargs(url, env={'MINIS_MCP_PROXY': proxy}) == {'trust_env': False}
assert m.proxy_kwargs('https://remote.invalid', env={'MINIS_MCP_PROXY': proxy}) == {'proxy': proxy, 'trust_env': False}
m.httpx.__version__ = '0.25.2'
assert m.proxy_kwargs('https://remote.invalid', env={'MINIS_MCP_PROXY': proxy})['proxies'] == proxy
for value in (proxy, proxy.replace('18080', '18081'), ''):
    token = m.mcp_proxy_context.set(value)
    try:
        assert m.proxy_kwargs('https://remote.invalid').get('proxies', '') == value
    finally: m.mcp_proxy_context.reset(token)
print('PASS: bounded source routing, two negative header guards, MCP loopback/httpx versions/change/clear')
print('NOT RUN: Swift compilation, URLSession proxy runtime, real provider or MCP requests.')

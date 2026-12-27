import { describe, expect, it } from 'vitest';

process.env['ARGUS_VECTOR_DB_PATH'] = ':memory:';
const { app } = await import('../src/server/http.js');

// The engine has no sign-in: only loopback names and allowed browser origins may reach it.
describe('foreign callers', () => {
  it('refuses a rebound host name on every route', async () => {
    const res = await app.request('/chat', { method: 'POST', headers: { host: 'attacker.example:3747' }, body: '{}' });
    expect(res.status).toBe(403);
  });

  it('refuses a browser request from an origin that is not allowed', async () => {
    const res = await app.request('/chat', {
      method: 'POST',
      headers: { host: 'localhost:3747', origin: 'https://attacker.example' },
      body: JSON.stringify({ message: 'hi' }),
    });
    expect(res.status).toBe(403);
  });

  it('serves a loopback caller', async () => {
    const res = await app.request('/health', { headers: { host: '127.0.0.1:3747' } });
    expect(res.status).toBe(200);
  });
});

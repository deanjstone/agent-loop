import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { request } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterAll, describe, expect, it } from 'vitest';

process.env['ARGUS_VECTOR_DB_PATH'] = ':memory:';
const { server } = await import('../src/server/http.js');
const { ArgusContext } = await import('../src/core/ArgusContext.js');

const send = (port: number, method: string, path: string): Promise<number> =>
  new Promise((resolve, reject) => {
    const req = request({ host: '127.0.0.1', port, method, path }, (res) => {
      res.resume();
      resolve(res.statusCode ?? 0);
    });
    req.on('error', reject);
    req.end();
  });

describe('server', () => {
  afterAll(() => {
    server.close();
  });

  it('answers a TRACE request with 405 and keeps serving', async () => {
    await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', () => resolve()));
    const address = server.address();
    if (address === null || typeof address === 'string') throw new Error('no port');

    expect(await send(address.port, 'TRACE', '/health')).toBe(405);
    expect(await send(address.port, 'GET', '/health')).toBe(200);
  });
});

describe('ArgusContext default vault', () => {
  it('honours ARGUS_VAULT_ROOT', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'vault-'));
    await writeFile(join(dir, 'note.md'), 'from the configured vault');
    const before = process.env['ARGUS_VAULT_ROOT'];
    process.env['ARGUS_VAULT_ROOT'] = dir;
    try {
      expect(await new ArgusContext().getFileContent('note.md')).toBe('from the configured vault');
    } finally {
      if (before === undefined) delete process.env['ARGUS_VAULT_ROOT'];
      else process.env['ARGUS_VAULT_ROOT'] = before;
      await rm(dir, { recursive: true, force: true });
    }
  });
});

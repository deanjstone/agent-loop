import { spawn, type ChildProcess } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { request } from 'node:http';
import { createServer } from 'node:net';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { afterEach, describe, expect, it } from 'vitest';

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)));

const children: ChildProcess[] = [];
const tempDirs: string[] = [];

afterEach(() => {
  for (const child of children.splice(0)) child.kill('SIGKILL');
  for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true });
});

async function freePort(): Promise<number> {
  const probe = createServer();
  await new Promise<void>((resolve) => probe.listen(0, '127.0.0.1', resolve));
  const address = probe.address();
  await new Promise<void>((resolve) => probe.close(() => resolve()));
  if (address === null || typeof address === 'string') throw new Error('no port assigned');
  return address.port;
}

function httpRequest(
  port: number,
  method: string,
  path: string,
  options: { headers?: Record<string, string>; body?: string } = {},
): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const req = request(
      { host: '127.0.0.1', port, method, path, headers: options.headers },
      (res) => {
        const chunks: Buffer[] = [];
        res.on('data', (chunk: Buffer) => chunks.push(chunk));
        res.on('end', () => resolve({ status: res.statusCode ?? 0, body: Buffer.concat(chunks).toString('utf8') }));
      },
    );
    req.on('error', reject);
    if (options.body !== undefined) req.write(options.body);
    req.end();
  });
}

describe('agent-engine outside settings', () => {
  it('starts with settings read from an env file outside the repo using invented values', async () => {
    const outsideDir = mkdtempSync(join(tmpdir(), 'agent-engine-outside-'));
    tempDirs.push(outsideDir);

    const vaultDir = join(outsideDir, 'invented-vault');
    mkdirSync(vaultDir, { recursive: true });
    writeFileSync(join(vaultDir, 'hello.md'), 'invented vault content\n');

    const identityPath = join(outsideDir, 'invented-identity.json');
    writeFileSync(
      identityPath,
      JSON.stringify({
        schema_version: 1,
        name: 'invented-deployment',
        persona: 'personas/invented.md',
        environment: 'wsl2',
      }),
    );

    const vectorDbPath = join(outsideDir, 'invented-vectors.db');
    const port = await freePort();
    const envFilePath = join(outsideDir, 'agent-engine.env');
    writeFileSync(
      envFilePath,
      [
        `ARGUS_PORT=${port}`,
        'ARGUS_HOST=127.0.0.1',
        'ARGUS_ALLOWED_HOSTS=invented-proxy.example',
        `ARGUS_VAULT_ROOT=${vaultDir}`,
        `ARGUS_VECTOR_DB_PATH=${vectorDbPath}`,
        `ARGUS_IDENTITY_PATH=${identityPath}`,
        'ARGUS_CORS_ORIGINS=https://invented-ui.example',
      ].join('\n') + '\n',
    );

    // Strip any ARGUS_* variables from the inherited environment so the service can only
    // obtain its settings from the outside env file.
    const cleanEnv: NodeJS.ProcessEnv = {};
    for (const [key, value] of Object.entries(process.env)) {
      if (!key.startsWith('ARGUS_') && value !== undefined) cleanEnv[key] = value;
    }

    const entryPoint = join(packageRoot, 'dist', 'server', 'http.js');
    const child = spawn(process.execPath, [`--env-file=${envFilePath}`, entryPoint], {
      cwd: outsideDir,
      env: cleanEnv,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    children.push(child);

    let stdout = '';
    let stderr = '';
    child.stderr?.on('data', (chunk: Buffer) => {
      stderr += chunk.toString();
    });

    await new Promise<void>((resolve, reject) => {
      child.once('exit', (code) => reject(new Error(`agent-engine exited early with code ${code}: ${stderr}`)));
      child.stdout?.on('data', (chunk: Buffer) => {
        stdout += chunk.toString();
        if (stdout.includes(`listening on port ${port}`)) resolve();
      });
    });

    // Health endpoint reflects the invented deployment identity from ARGUS_IDENTITY_PATH.
    const health = await httpRequest(port, 'GET', '/health');
    expect(health.status).toBe(200);
    expect(JSON.parse(health.body)).toEqual({
      ok: true,
      agent: 'ARGUS-v2',
      deployment: 'invented-deployment',
    });

    // Allowed host from ARGUS_ALLOWED_HOSTS is accepted; unknown host is rejected.
    const allowedHost = await httpRequest(port, 'GET', '/health', {
      headers: { Host: 'invented-proxy.example' },
    });
    expect(allowedHost.status).toBe(200);

    const rejectedHost = await httpRequest(port, 'GET', '/health', {
      headers: { Host: 'unlisted-host.example' },
    });
    expect(rejectedHost.status).toBe(403);

    // Allowed browser origin from ARGUS_CORS_ORIGINS is accepted; unlisted origin is rejected.
    const allowedOrigin = await httpRequest(port, 'GET', '/health', {
      headers: { Origin: 'https://invented-ui.example' },
    });
    expect(allowedOrigin.status).toBe(200);

    const rejectedOrigin = await httpRequest(port, 'GET', '/health', {
      headers: { Origin: 'https://unlisted-ui.example' },
    });
    expect(rejectedOrigin.status).toBe(403);

    // Context route reads from the invented ARGUS_VAULT_ROOT.
    const contextRead = await httpRequest(port, 'POST', '/context/read', {
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ fileName: 'hello.md' }),
    });
    expect(contextRead.status).toBe(200);
    expect(JSON.parse(contextRead.body)).toEqual({ content: 'invented vault content\n' });

    // Vector database was created at the invented ARGUS_VECTOR_DB_PATH outside the repo.
    expect(existsSync(vectorDbPath)).toBe(true);
  });
});

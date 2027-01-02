import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { requireSetting } from '../src/lib/settings.js';
import { buildRegistry } from '../src/lib/links.js';
import { ArgusContext } from '../src/core/ArgusContext.js';

describe('agent-engine settings file reader', () => {
  let tmpDir: string | undefined;

  afterEach(async () => {
    if (tmpDir) {
      await rm(tmpDir, { recursive: true, force: true });
      tmpDir = undefined;
    }
  });

  it('reads domain and tailnetHost from AGENT_LOOP_SETTINGS', async () => {
    tmpDir = await mkdtemp(join(tmpdir(), 'settings-'));
    const settingsFile = join(tmpDir, 'settings.env');
    await writeFile(
      settingsFile,
      [
        '# comment',
        'AGENT_LOOP_DOMAIN="portal.example.invalid"',
        'ARGUS_CONFIG_TAILNET_HOST_HOMELAB=homelab.example.invalid',
      ].join('\n'),
    );

    const registry = buildRegistry({ AGENT_LOOP_SETTINGS: settingsFile });
    expect(registry.domain).toBe('portal.example.invalid');
    expect(registry.cookieDomain).toBe('.portal.example.invalid');
    expect(registry.tailnetHost).toBe('homelab.example.invalid');
  });

  it('fails with an error naming the key and settings file when missing', async () => {
    tmpDir = await mkdtemp(join(tmpdir(), 'settings-'));
    const settingsFile = join(tmpDir, 'missing.env');

    expect(() => requireSetting('AGENT_LOOP_DOMAIN', { AGENT_LOOP_SETTINGS: settingsFile })).toThrow(
      new RegExp(`AGENT_LOOP_DOMAIN.*${settingsFile.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`),
    );
  });

  it('ArgusContext reads ARGUS_VAULT_ROOT from AGENT_LOOP_SETTINGS and fails when missing', async () => {
    tmpDir = await mkdtemp(join(tmpdir(), 'vault-settings-'));
    const settingsFile = join(tmpDir, 'settings.env');
    await writeFile(join(tmpDir, 'hello.md'), 'from settings file');
    await writeFile(settingsFile, `ARGUS_VAULT_ROOT=${tmpDir}\n`);

    const prevVault = process.env['ARGUS_VAULT_ROOT'];
    const prevSettings = process.env['AGENT_LOOP_SETTINGS'];
    delete process.env['ARGUS_VAULT_ROOT'];
    process.env['AGENT_LOOP_SETTINGS'] = settingsFile;
    try {
      expect(await new ArgusContext().getFileContent('hello.md')).toBe('from settings file');

      process.env['AGENT_LOOP_SETTINGS'] = join(tmpDir, 'empty.env');
      await expect(new ArgusContext().getFileContent('hello.md')).rejects.toThrow(/ARGUS_VAULT_ROOT/);
    } finally {
      if (prevVault === undefined) delete process.env['ARGUS_VAULT_ROOT'];
      else process.env['ARGUS_VAULT_ROOT'] = prevVault;
      if (prevSettings === undefined) delete process.env['AGENT_LOOP_SETTINGS'];
      else process.env['AGENT_LOOP_SETTINGS'] = prevSettings;
    }
  });
});

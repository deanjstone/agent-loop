import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { afterEach, describe, expect, it } from 'vitest';
import { requireSetting } from '../src/lib/settings.js';

describe('agent-cli settings file reader', () => {
  let tmpDir: string | undefined;

  afterEach(async () => {
    if (tmpDir) {
      await rm(tmpDir, { recursive: true, force: true });
      tmpDir = undefined;
    }
  });

  it('reads ARGUS_VAULT_ROOT from AGENT_LOOP_SETTINGS', async () => {
    tmpDir = await mkdtemp(join(tmpdir(), 'cli-settings-'));
    const settingsFile = join(tmpDir, 'settings.env');
    await writeFile(settingsFile, 'ARGUS_VAULT_ROOT="/tmp/test-vault"\n');

    expect(requireSetting('ARGUS_VAULT_ROOT', { AGENT_LOOP_SETTINGS: settingsFile })).toBe('/tmp/test-vault');
  });

  it('fails with an error naming the key and file when missing', async () => {
    tmpDir = await mkdtemp(join(tmpdir(), 'cli-settings-'));
    const settingsFile = join(tmpDir, 'missing.env');

    expect(() => requireSetting('ARGUS_VAULT_ROOT', { AGENT_LOOP_SETTINGS: settingsFile })).toThrow(
      new RegExp(`ARGUS_VAULT_ROOT.*${settingsFile.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`),
    );
  });
});

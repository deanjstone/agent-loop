import { readFile, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { requireSetting } from '../lib/settings.js';

export class ArgusContext {
  private explicitVaultPath: string | undefined;
  private memoryCache: Map<string, string>;

  constructor(vaultPath?: string) {
    this.explicitVaultPath = vaultPath;
    this.memoryCache = new Map();
  }

  private getVaultPath(): string {
    return resolve(this.explicitVaultPath ?? requireSetting('ARGUS_VAULT_ROOT'));
  }

  async getFileContent(fileName: string): Promise<string> {
    const cached = this.memoryCache.get(fileName);
    if (cached !== undefined) {
      return cached;
    }

    const content = await readFile(join(this.getVaultPath(), fileName), 'utf-8');
    this.memoryCache.set(fileName, content);
    return content;
  }

  async updateFile(fileName: string, content: string): Promise<void> {
    await writeFile(join(this.getVaultPath(), fileName), content, 'utf-8');
    this.memoryCache.set(fileName, content);
  }
}

export const argusContext = new ArgusContext();

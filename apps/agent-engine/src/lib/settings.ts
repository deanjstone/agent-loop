import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

export function settingsFilePath(env: NodeJS.ProcessEnv = process.env): string {
  const configured = env['AGENT_LOOP_SETTINGS']?.trim();
  return configured || join(homedir(), '.config', 'agent-loop', 'settings.env');
}

function parseSettingsFile(filePath: string): Record<string, string> {
  let content: string;
  try {
    content = readFileSync(filePath, 'utf8');
  } catch {
    return {};
  }
  const values: Record<string, string> = {};
  for (const rawLine of content.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    const eq = line.indexOf('=');
    if (eq === -1) continue;
    const k = line.slice(0, eq).trim();
    let v = line.slice(eq + 1).trim();
    if ((v.startsWith('"') && v.endsWith('"')) || (v.startsWith("'") && v.endsWith("'"))) {
      v = v.slice(1, -1);
    }
    if (k && v) values[k] = v;
  }
  return values;
}

export function requireSetting(key: string, env: NodeJS.ProcessEnv = process.env): string {
  const fromEnv = env[key]?.trim();
  if (fromEnv) return fromEnv;
  const filePath = settingsFilePath(env);
  const fromFile = parseSettingsFile(filePath)[key];
  if (fromFile) return fromFile;
  throw new Error(
    `Missing required setting ${key}: set ${key}=<value> in ${filePath} (see settings.example.env) or in the environment`
  );
}

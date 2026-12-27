// Shared by the sample_board clients in this directory (argus#476, argus#477):
// the device token, the board's URL, and which repo a directory belongs to.
// Node builtins only. The repo is reported raw (a `.sample_board-id` key or the
// `origin` URL); the board normalises it, so no normaliser lives client-side.
import { execFileSync } from 'node:child_process'
import { readFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'

export const STATE_DIR = join(homedir(), '.argus', 'sample_board')
export const TOKEN_FILE = join(STATE_DIR, 'token')
const HOST_KEY = 'EXAMPLE_REPO_TAILNET_HOST_EXHOSTA'

/** The exhosta's tailnet name, a private value (example_conf#1430): the environment, else
 *  ~/.argus/private/<key> (scripts/private-value.sh --sync writes it, on Windows too); '' if neither. */
function exhostaHost() {
  const fromEnv = process.env[HOST_KEY]?.trim()
  if (fromEnv) return fromEnv
  try {
    return readFileSync(join(homedir(), '.argus', 'private', HOST_KEY), 'utf8').trim()
  } catch {
    return ''
  }
}

const host = exhostaHost()
export const BOARD_URL = process.env.NOTICE_BOARD_URL || (host ? `https://${host}` : '')

/** NOTICE_BOARD_TOKEN, else the token file written by scripts/sample_board-client-token.sh; '' if neither. */
export function readToken() {
  const fromEnv = process.env.NOTICE_BOARD_TOKEN?.trim()
  if (fromEnv) return fromEnv
  try {
    return readFileSync(TOKEN_FILE, 'utf8').trim()
  } catch (error) {
    if (error.code === 'ENOENT') return ''
    throw error
  }
}

function git(cwd, args) {
  try {
    return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim()
  } catch {
    // Not a repo, no origin, or a missing directory: no repo to report.
    return ''
  }
}

/** `{ repo }` from a committed .sample_board-id, else `{ origin }`, else null. */
export function repoOf(dir) {
  const root = git(dir, ['rev-parse', '--show-toplevel'])
  if (!root) return null
  try {
    const override = readFileSync(join(root, '.sample_board-id'), 'utf8').trim()
    if (override) return { repo: override }
  } catch (error) {
    if (error.code !== 'ENOENT') throw error
  }
  const origin = git(root, ['remote', 'get-url', 'origin'])
  return origin ? { origin } : null
}

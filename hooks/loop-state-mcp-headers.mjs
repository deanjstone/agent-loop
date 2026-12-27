#!/usr/bin/env node
// headersHelper for the loop-state MCP server (argus apps/loop-state-mcp, example_conf#669).
// Claude Code runs it before connecting and sends the JSON it prints as request headers.
// The server takes the caller's role from the bearer token alone, so this picks the token
// by where the session runs. The workspaces are the charter map, envs/hstb/charters.txt
// (`<role>:<workspace>[:<charter>]`), and the most specific workspace containing the session's
// directory wins, across every role (example_conf#1622): the tick at ~/aquila/opsmgr is nested
// inside the owner's ~/aquila, and must keep the orchestrator tokens there.
//
//   orchestrator role (`direction`, `afk`)   that role's token; `--as-afk` sends afk
//   `owner`                                  direction (for owner_turn); `--as-afk` sends worker
//   anywhere else, or unplaceable            worker, the least-privileged role
//
// `owner` is the owner's pathway, ~/aquila (owner decisions 13-14, example_conf#1622). The owner
// role calls owner_turn, a direction tool, so the plain entry sends it the direction token; the
// server refuses every other write from its registered thread id (argus#54). It holds no afk token.
//
// It is registered once, at user scope. A local-scope entry per workspace would run its
// headersHelper only once that workspace's trust dialog has been accepted. A user-scope
// helper runs in Claude's config dir, not the session's directory, so the session's
// directory is the Claude process's cwd: /proc/$CLAUDE_PID/cwd when CLAUDE_PID is set, else
// the nearest ancestor process named `claude` (`claude -p` and the SDK's stream-json mode,
// which T3 runs, set no CLAUDE_PID for the helper; seen live on Claude Code 2.1.302), else
// its own cwd.
//
// `--as-afk` is for the second entry, `loop-state-afk` (example_conf#797). The tick holds both
// loop-state roles, and the server takes the role from the token alone, so it needs one server
// entry per token. With the flag, a session in an orchestrator workspace sends the afk token;
// every other session sends the worker token, so a worker never holds afk. LOOP_STATE_TOKEN
// belongs to the plain entry and is ignored.
//
// The tick is identified by thread, not by cwd (example_conf#1812). When T3CODE_THREAD_ID names the
// direction lease holder (`<state>/direction.thread`, state dir `LOOP_WAKE_STATE_DIR` or
// ~/.argus/loop-wake), the session is the direction role wherever it runs, so the tick in the
// owner's ~/aquila gets the orchestrator tokens and the owner chat there keeps the owner token.
//
// It also sends `X-T3-Thread-Id` from T3CODE_THREAD_ID when that is set, and leaves the header
// out when it is not (argus/51; the server half is argus a8bfcde).
//
// The token comes from LOOP_STATE_TOKEN, else ~/.argus/loop-state/<role>.token, written by
// scripts/loop-state-client-token.sh. Node builtins only.
import { readFileSync, readlinkSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'

const ORCHESTRATOR_ROLES = ['afk', 'direction']
const OWNER_ROLE = 'owner'
// Node resolves the ~/.argus/hooks link, so this is the example_conf checkout.
const CHARTERS_FILE = process.env.LOOP_STATE_CHARTERS || join(dirname(fileURLToPath(import.meta.url)), '..', 'envs', 'hstb', 'charters.txt')

function cwdOf(pid) {
  try {
    return readlinkSync(`/proc/${pid}/cwd`)
  } catch {
    // No /proc, or the process is gone.
    return null
  }
}

const SESSION_ANCESTORS = new Set(['claude', 'agy', 'opencode', 'opencode.exe', 'kiro-cli', 'codex', 'cursor-agent'])

/** The nearest ancestor whose command name is a known coding-agent harness, from /proc/<pid>/stat. */
function sessionAncestor() {
  let pid = process.ppid
  for (let depth = 0; pid > 1 && depth < 16; depth += 1) {
    let stat
    try {
      stat = readFileSync(`/proc/${pid}/stat`, 'utf8')
    } catch {
      return null
    }
    // "pid (comm) state ppid …"; comm may itself contain spaces or parentheses.
    const open = stat.indexOf('(')
    const close = stat.lastIndexOf(')')
    const comm = stat.slice(open + 1, close)
    if (SESSION_ANCESTORS.has(comm)) return pid
    pid = Number(stat.slice(close + 2).split(' ')[1])
  }
  return null
}

function sessionDir() {
  const pid = process.env.CLAUDE_PID
  const fromPid = pid && /^\d+$/.test(pid) ? cwdOf(pid) : null
  if (fromPid) return fromPid
  const ancestor = sessionAncestor()
  return (ancestor && cwdOf(ancestor)) || process.cwd()
}

/** `[role, workspace]` pairs from the charter map's `<role>:<workspace>[:<charter>]` lines; comments and blank lines skipped. */
function readWorkspaces() {
  let text
  try {
    text = readFileSync(CHARTERS_FILE, 'utf8')
  } catch (error) {
    if (error.code === 'ENOENT') return []
    throw error
  }
  const workspaces = []
  for (const line of text.split('\n')) {
    const trimmed = line.trim()
    if (!trimmed || trimmed.startsWith('#')) continue
    const separator = trimmed.indexOf(':')
    if (separator <= 0) continue
    const workspace = trimmed.slice(separator + 1).split(':')[0].trim()
    if (workspace) workspaces.push([trimmed.slice(0, separator), workspace])
  }
  return workspaces
}

function expandHome(path) {
  return path === '~' || path.startsWith('~/') ? join(homedir(), path.slice(1)) : path
}

/** The T3 thread id of the direction lease holder (the tick), or '' when no lease file exists. */
function directionLeaseThread() {
  const stateDir = process.env.LOOP_WAKE_STATE_DIR || join(homedir(), '.argus', 'loop-wake')
  try {
    return readFileSync(join(stateDir, 'direction.thread'), 'utf8').trim()
  } catch (error) {
    if (error.code === 'ENOENT') return ''
    throw error
  }
}

/** The session role: direction for the lease holder's thread, else the role of its directory's workspace. */
function sessionRoleOf() {
  const threadId = process.env.T3CODE_THREAD_ID?.trim() || ''
  if (threadId && threadId === directionLeaseThread()) return 'direction'
  return roleOf(resolve(sessionDir()))
}

/** The session role for `dir`: the role of the longest workspace containing it. */
function roleOf(dir) {
  let best = { role: 'worker', length: -1 }
  for (const [role, path] of readWorkspaces()) {
    if (!ORCHESTRATOR_ROLES.includes(role) && role !== OWNER_ROLE) continue
    const workspace = resolve(expandHome(path))
    if (dir !== workspace && !dir.startsWith(workspace + sep)) continue
    if (workspace.length > best.length) best = { role, length: workspace.length }
  }
  return best.role
}

/** The token role a session in `sessionRole` sends: the owner role is direction on the plain entry, worker on `--as-afk`. */
function tokenRole(sessionRole, asAfk) {
  if (sessionRole === OWNER_ROLE) return asAfk ? 'worker' : 'direction'
  return asAfk && sessionRole !== 'worker' ? 'afk' : sessionRole
}

function readToken(role, { useEnv }) {
  const fromEnv = useEnv ? process.env.LOOP_STATE_TOKEN?.trim() : ''
  if (fromEnv) return fromEnv
  try {
    return readFileSync(join(homedir(), '.argus', 'loop-state', `${role}.token`), 'utf8').trim()
  } catch (error) {
    if (error.code === 'ENOENT') return ''
    throw error
  }
}

const asAfk = process.argv.includes('--as-afk')
const sessionRole = sessionRoleOf()
const role = tokenRole(sessionRole, asAfk)
const token = readToken(role, { useEnv: !asAfk })
if (!token) {
  console.error(`loop-state: no ${role} token in LOOP_STATE_TOKEN or ~/.argus/loop-state/${role}.token. Run scripts/loop-state-client-token.sh in example_conf.`)
  process.exit(1)
}
const headers = { Authorization: `Bearer ${token}` }
// T3 sets T3CODE_THREAD_ID in each Claude process's env and this helper is that process's
// child, so it names the thread making the call. A fork is a new T3 thread with its own id,
// which is what lets the server refuse a call naming a different thread (argus/51).
const threadId = process.env.T3CODE_THREAD_ID?.trim()
if (threadId) headers['X-T3-Thread-Id'] = threadId
console.log(JSON.stringify(headers))

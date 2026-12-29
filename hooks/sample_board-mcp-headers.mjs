#!/usr/bin/env node
// headersHelper for the sample_board MCP server (argus#477). Claude Code runs it
// before connecting and sends the JSON it prints as request headers: the device
// token, and which repo this session is in, so the board tools can default
// their `repo`. A user-scope server's helper runs in ~/.claude, not the
// session's directory, so the repo comes from the Claude process's cwd
// (/proc/$CLAUDE_PID/cwd). Windows has no /proc: there the helper's own cwd is
// used, which is right only for project-scope servers, and the agent passes
// `repo` explicitly otherwise. The server normalises the
// origin, so no normaliser lives here. Node builtins only: the same file runs
// on WSL2 and native Windows.
//
// Token and repo discovery are shared with the session hook: sample_board-client.mjs.
import { readFileSync, readlinkSync } from 'node:fs'

import { TOKEN_FILE, readToken, repoOf } from './sample_board-client.mjs'

function cwdOf(pid) {
  try {
    return readlinkSync(`/proc/${pid}/cwd`)
  } catch {
    return null
  }
}

function sessionAncestor() {
  let pid = process.ppid
  for (let depth = 0; pid > 1 && depth < 16; depth += 1) {
    let stat
    try {
      stat = readFileSync(`/proc/${pid}/stat`, 'utf8')
    } catch {
      return null
    }
    const open = stat.indexOf('(')
    const close = stat.lastIndexOf(')')
    const comm = stat.slice(open + 1, close)
    if (comm === 'claude' || comm === 'agy') return pid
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

const token = readToken()
if (!token) {
  console.error(`sample_board: no device token in NOTICE_BOARD_TOKEN or ${TOKEN_FILE}. Run scripts/sample_board-client-token.sh in example_conf.`)
  process.exit(1)
}
const target = repoOf(sessionDir())
const repoHeaders = target?.repo ? { 'X-Board-Repo': target.repo } : target?.origin ? { 'X-Board-Origin': target.origin } : {}
console.log(JSON.stringify({ Authorization: `Bearer ${token}`, ...repoHeaders }))

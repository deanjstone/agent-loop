import { spawn, type ChildProcess } from 'node:child_process'
import { copyFileSync, existsSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

import { afterEach, describe, expect, it } from 'vitest'

import { openStore } from '../src/store.js'

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)))
const SHUTDOWN_BUDGET_MS = 5_000

const INVENTED_TOKENS = {
  afk: 'invented-afk-token-000000000001',
  direction: 'invented-dir-token-000000000002',
  worker: 'invented-wrk-token-000000000003',
  promotion: 'invented-promo-token-0000000004',
}

const children: ChildProcess[] = []
const tempDirs: string[] = []

afterEach(() => {
  for (const child of children.splice(0)) child.kill('SIGKILL')
  for (const dir of tempDirs.splice(0)) rmSync(dir, { recursive: true, force: true })
})

async function freePort(): Promise<number> {
  const probe = createServer()
  await new Promise<void>((resolve) => probe.listen(0, '127.0.0.1', resolve))
  const address = probe.address()
  await new Promise<void>((resolve) => probe.close(() => resolve()))
  if (address === null || typeof address === 'string') throw new Error('no port assigned')
  return address.port
}

async function startWithOutsideEnv(envFilePath: string): Promise<ChildProcess> {
  // Strip any LOOP_STATE_* variables so the service can only read settings from the outside file.
  const cleanEnv: NodeJS.ProcessEnv = {}
  for (const [key, value] of Object.entries(process.env)) {
    if (!key.startsWith('LOOP_STATE_') && value !== undefined) cleanEnv[key] = value
  }

  const child = spawn(process.execPath, [`--env-file=${envFilePath}`, '--import', 'tsx', 'src/index.ts'], {
    cwd: packageRoot,
    env: cleanEnv,
    stdio: ['ignore', 'pipe', 'pipe'],
  })
  children.push(child)

  let stdout = ''
  let stderr = ''
  child.stderr?.on('data', (chunk: Buffer) => {
    stderr += chunk.toString()
  })

  await new Promise<void>((resolve, reject) => {
    child.once('exit', (code) => reject(new Error(`loop-state-mcp exited early with code ${code}: ${stderr}`)))
    child.stdout?.on('data', (chunk: Buffer) => {
      stdout += chunk.toString()
      if (stdout.includes('listening')) resolve()
    })
  })
  return child
}

async function callMcpTool(
  port: number,
  token: string,
  name: string,
  args: Record<string, unknown> = {},
): Promise<{ status: number; body: Record<string, unknown> }> {
  const response = await fetch(`http://127.0.0.1:${port}/mcp`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${token}`,
      'content-type': 'application/json',
      accept: 'application/json, text/event-stream',
    },
    body: JSON.stringify({
      jsonrpc: '2.0',
      id: 1,
      method: 'tools/call',
      params: { name, arguments: args },
    }),
  })
  const text = await response.text()
  const dataLine = text
    .split('\n')
    .find((line) => line.startsWith('data: '))
  const jsonText = dataLine ? dataLine.slice('data: '.length) : text
  return { status: response.status, body: JSON.parse(jsonText) as Record<string, unknown> }
}

describe('loop-state-mcp outside settings and scratch database copy', () => {
  it('starts with settings read from outside the repo and serves a scratch copy of a current-schema database', async () => {
    const outsideDir = mkdtempSync(join(tmpdir(), 'loop-state-outside-'))
    tempDirs.push(outsideDir)

    const prevOld = process.env['AGENT_LOOP_CONFIG_REPO_OLD']
    const prevNew = process.env['AGENT_LOOP_CONFIG_REPO_NEW']
    process.env['AGENT_LOOP_CONFIG_REPO_OLD'] = 'example-org/example_conf'
    process.env['AGENT_LOOP_CONFIG_REPO_NEW'] = 'example-org/config'
    try {

    // 1. Create a database with the current schema and seed invented state, then copy it to a scratch file.
    const sourceDbPath = join(outsideDir, 'source-loop.db')
    const seeded = openStore({ path: sourceDbPath })
    seeded.slotStart('afk', 'example-owner/example-repo#42', 'thread-invented-1', 'wsl2')
    seeded.leaseMove('direction', { role: 'afk', to_thread_id: 'tick-invented-1' })
    const tick = seeded.statusTick('afk', {
      thread_id: 'tick-invented-1',
      directives_version: 'invented-v1',
      needs_owner: [],
    })
    expect(tick.recorded).toBe(true)
    seeded.close()

    const scratchDbPath = join(outsideDir, 'scratch-copy-loop.db')
    copyFileSync(sourceDbPath, scratchDbPath)

    // 2. Write invented settings to an env file outside the repo.
    const port = await freePort()
    const envFilePath = join(outsideDir, 'loop-state-mcp.env')
    writeFileSync(
      envFilePath,
      [
        `LOOP_STATE_TOKENS=afk=${INVENTED_TOKENS.afk},direction=${INVENTED_TOKENS.direction},worker=${INVENTED_TOKENS.worker}`,
        `LOOP_STATE_PROMOTION_TOKEN=${INVENTED_TOKENS.promotion}`,
        'LOOP_STATE_HOST=127.0.0.1',
        `LOOP_STATE_PORT=${port}`,
        `LOOP_STATE_DB=${scratchDbPath}`,
        'AGENT_LOOP_CONFIG_REPO_OLD=example-org/example_conf',
        'AGENT_LOOP_CONFIG_REPO_NEW=example-org/config',
      ].join('\n') + '\n',
    )

    // 3. Start loop-state-mcp with only the outside env file.
    const child = await startWithOutsideEnv(envFilePath)

    // Health check passes.
    const healthRes = await fetch(`http://127.0.0.1:${port}/healthz`)
    expect(healthRes.status).toBe(200)
    expect(await healthRes.json()).toMatchObject({ ok: true })

    // Unauthenticated MCP call is rejected.
    const unauthRes = await fetch(`http://127.0.0.1:${port}/mcp`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/list' }),
    })
    expect(unauthRes.status).toBe(401)

    // Authenticated MCP call with invented token reads the seeded slot from the scratch copy.
    const slotsRes = await callMcpTool(port, INVENTED_TOKENS.afk, 'slot_list', {})
    expect(slotsRes.status).toBe(200)
    const slotsText = ((slotsRes.body['result'] as { content: Array<{ text: string }> }).content[0]?.text) ?? ''
    const slotsPayload = JSON.parse(slotsText) as { slots: Array<{ issue: string; host: string }> }
    expect(slotsPayload.slots).toEqual(
      expect.arrayContaining([
        expect.objectContaining({
          issue: 'example-owner/example-repo#42',
          thread_id: 'thread-invented-1',
          host: 'wsl2',
        }),
      ]),
    )

    // Authenticated status_read with the invented direction token reflects the seeded tick.
    const statusRes = await callMcpTool(port, INVENTED_TOKENS.direction, 'status_read', {})
    expect(statusRes.status).toBe(200)
    const statusText = ((statusRes.body['result'] as { content: Array<{ text: string }> }).content[0]?.text) ?? ''
    const statusPayload = JSON.parse(statusText) as {
      thread_id: string
      directives_version: string
    }
    expect(statusPayload).toMatchObject({
      thread_id: 'tick-invented-1',
      directives_version: 'invented-v1',
    })

    // Promotion route honours the invented LOOP_STATE_PROMOTION_TOKEN from the outside env file.
    const promoRes = await fetch(`http://127.0.0.1:${port}/events/promoted`, {
      method: 'POST',
      headers: {
        authorization: `Bearer ${INVENTED_TOKENS.promotion}`,
        'content-type': 'application/json',
      },
      body: JSON.stringify({
        repo: 'example-owner/example-repo',
        from_sha: 'a'.repeat(40),
        to_sha: 'b'.repeat(40),
        at: '2027-01-01T00:05:00.000Z',
        source: 'approve',
      }),
    })
    expect(promoRes.status).toBe(200)

    // Worker token from the outside env file can report against the seeded slot on the scratch copy.
    const reportRes = await callMcpTool(port, INVENTED_TOKENS.worker, 'slot_report', {
      issue: 'example-owner/example-repo#42',
      thread_id: 'thread-invented-1',
      outcome: 'complete',
      note: 'scratch copy write verified',
    })
    expect(reportRes.status).toBe(200)
    expect((reportRes.body['result'] as { isError?: boolean }).isError).not.toBe(true)

    // Clean shutdown checkpoints WAL on the scratch copy.
    const exited = new Promise<{ code: number | null; signal: NodeJS.Signals | null }>((resolve) => {
      child.once('exit', (code, signal) => resolve({ code, signal }))
    })
    child.kill('SIGTERM')
    const result = await Promise.race([
      exited,
      new Promise<'timeout'>((resolve) => setTimeout(() => resolve('timeout'), SHUTDOWN_BUDGET_MS)),
    ])
    expect(result).toEqual({ code: 0, signal: null })
    expect(existsSync(`${scratchDbPath}-wal`)).toBe(false)

    // Reopen the scratch copy and confirm the slot_report write persisted.
    const reopened = openStore({ path: scratchDbPath })
    try {
      const persisted = reopened.slotList('afk')
      expect(persisted).toEqual(
        expect.arrayContaining([
          expect.objectContaining({
            issue: 'example-owner/example-repo#42',
            report: expect.objectContaining({
              outcome: 'complete',
              note: 'scratch copy write verified',
            }),
          }),
        ]),
      )
    } finally {
      reopened.close()
    }
    } finally {
      if (prevOld === undefined) delete process.env['AGENT_LOOP_CONFIG_REPO_OLD']
      else process.env['AGENT_LOOP_CONFIG_REPO_OLD'] = prevOld
      if (prevNew === undefined) delete process.env['AGENT_LOOP_CONFIG_REPO_NEW']
      else process.env['AGENT_LOOP_CONFIG_REPO_NEW'] = prevNew
    }
  })
})

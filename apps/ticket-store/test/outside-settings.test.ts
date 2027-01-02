import { spawn, type ChildProcess } from 'node:child_process'
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:net'
import { tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

import { afterEach, describe, expect, it } from 'vitest'

import { rebuildIndex } from '../src/index-db.js'
import { writeTicket } from '../src/store.js'
import { parseTicket } from '../src/ticket.js'

const packageRoot = dirname(dirname(fileURLToPath(import.meta.url)))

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

describe('ticket-store outside settings', () => {
  it('starts ticket serve with TICKET_DIR and TICKET_INDEX read from an env file outside the repo', async () => {
    const outsideDir = mkdtempSync(join(tmpdir(), 'ticket-store-outside-'))
    tempDirs.push(outsideDir)

    const ticketDir = join(outsideDir, 'invented-tickets')
    const indexPath = join(outsideDir, 'invented-index.db')
    const ticket = parseTicket(
      [
        '---',
        'id: invented-ticket-1',
        'title: Invented ticket from outside settings',
        'repo: example-owner/example-repo',
        'wave: w1',
        'mode: afk',
        'type: feat',
        'state: open',
        'created: 2027-01-01',
        '---',
        '',
        '## Problem',
        'Invented problem.',
        '',
        '## Acceptance',
        '- Invented acceptance.',
        '',
      ].join('\n'),
    )
    await writeTicket(ticketDir, ticket)
    await rebuildIndex({ ticketDir, dbPath: indexPath, now: new Date('2027-01-01T00:00:00Z') })

    const port = await freePort()
    const envFilePath = join(outsideDir, 'ticket-store.env')
    writeFileSync(
      envFilePath,
      [`TICKET_DIR=${ticketDir}`, `TICKET_INDEX=${indexPath}`].join('\n') + '\n',
    )

    const cleanEnv: NodeJS.ProcessEnv = {}
    for (const [key, value] of Object.entries(process.env)) {
      if (!key.startsWith('TICKET_') && value !== undefined) cleanEnv[key] = value
    }

    const child = spawn(
      process.execPath,
      [`--env-file=${envFilePath}`, '--import', 'tsx', 'src/cli.ts', 'serve', '--host', '127.0.0.1', '--port', String(port)],
      {
        cwd: packageRoot,
        env: cleanEnv,
        stdio: ['ignore', 'pipe', 'pipe'],
      },
    )
    children.push(child)

    let stdout = ''
    let stderr = ''
    child.stderr?.on('data', (chunk: Buffer) => {
      stderr += chunk.toString()
    })

    await new Promise<void>((resolve, reject) => {
      child.once('exit', (code) => reject(new Error(`ticket serve exited early with code ${code}: ${stderr}`)))
      child.stdout?.on('data', (chunk: Buffer) => {
        stdout += chunk.toString()
        if (stdout.includes(String(port))) resolve()
      })
    })

    const health = await fetch(`http://127.0.0.1:${port}/health`)
    expect(health.status).toBe(200)
    expect(await health.json()).toEqual({ index: 'present' })

    const rank = await fetch(`http://127.0.0.1:${port}/rank`)
    expect(rank.status).toBe(200)
    const rows = (await rank.json()) as Array<{ id: string; title: string }>
    expect(rows).toEqual([
      expect.objectContaining({
        id: 'invented-ticket-1',
        title: 'Invented ticket from outside settings',
      }),
    ])
  })
})

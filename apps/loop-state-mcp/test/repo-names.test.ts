import { describe, expect, it } from 'vitest'

import { text, world } from './helpers.js'
import { ladderWorld } from './ladder-world.js'

/**
 * The config repo is being renamed `example_conf` -> `config` (example_conf#1966). Slots, the
 * directives and callers can name it either way during the change, so both are one repo here.
 */
const OLD = 'acme-org/example_conf'
const NEW = 'acme-org/config'

describe.each([
  ['a slot stored under the old name', OLD, NEW],
  ['a slot stored under the new name', NEW, OLD],
])('%s', (_, stored, asked) => {
  it('refuses a second worker for the same issue under the other name', async () => {
    const afk = await world().as('afk')
    await afk.ok('slot_start', { issue: `${stored}#7`, thread_id: 'worker-1' })
    const again = await afk.call('slot_start', { issue: `${asked}#7`, thread_id: 'worker-2' })
    expect(again.isError).toBe(true)
    expect(text(again)).toMatch(/already holds a running slot/)
  })

  it('takes every slot write under the other name', async () => {
    const { as } = world()
    const afk = await as('afk')
    const aquila = await as('direction')
    const worker = await as('worker')
    const issue = `${asked}#7`
    await afk.ok('slot_start', { issue: `${stored}#7`, thread_id: 'worker-1' })
    await worker.ok('slot_await_ci', { issue, thread_id: 'worker-1', ref: '0123456' })
    await aquila.ok('slot_resume_ci', { issue })
    await afk.ok('slot_park', { issue })
    await aquila.ok('slot_unpark', { issue })
    await afk.ok('slot_start', { issue, thread_id: 'worker-1' })
    await worker.ok('slot_report', { issue, thread_id: 'worker-1', outcome: 'complete' })
    expect((await afk.ok('slot_list')).slots).toEqual([expect.objectContaining({ issue: `${stored}#7`, state: 'running' })])
    await afk.ok('slot_close', { issue, verified: 'Verified: merged' })
    expect((await afk.ok('slot_list')).slots).toEqual([])
  })

  it('frees a slot under the other name', async () => {
    const afk = await world().as('afk')
    await afk.ok('slot_start', { issue: `${stored}#7`, thread_id: 'worker-1' })
    await afk.ok('slot_free', { issue: `${asked}#7`, reason: 'test' })
    expect((await afk.ok('slot_list')).slots).toEqual([])
  })

  it('rebuilds to no change when GitHub names the issue the other way', async () => {
    const afk = await world().as('afk')
    await afk.ok('slot_start', { issue: `${stored}#7`, thread_id: 'worker-1' })
    const plan = await afk.ok('slot_rebuild', {
      issues: [{ issue: `${asked}#7`, assigned: true, needs_owner: false, claimed_by: 'worker-1' }],
      threads: [{ thread_id: 'worker-1', state: 'running', issue: `${asked}#7` }],
    })
    expect(plan).toMatchObject({ agrees: true, changes: [] })
  })

  it('keeps the repo exempt from the caps when the tick names it the other way', async () => {
    const { afk, tick } = await ladderWorld()
    await afk.ok('status_tick', tick(0, { total_cap: 1, budget_exempt_repos: [stored] }))
    await afk.ok('slot_start', { issue: 'deanjstone/argus#1', thread_id: 'w1' })
    await afk.ok('slot_start', { issue: `${asked}#2`, thread_id: 'w2' })
    const second = await afk.call('slot_start', { issue: `${stored}#3`, thread_id: 'w3' })
    expect(text(second)).toMatch(/already runs a slot/)
  })
})

it('keeps any other repo and any other owner apart', async () => {
  const { as } = world()
  const afk = await as('afk')
  for (const [n, repo] of ['deanjstone/argus', 'acme-org/argus', 'someone/config', NEW].entries()) {
    await afk.ok('slot_start', { issue: `${repo}#7`, thread_id: `worker-${n}` })
  }
  expect((await afk.ok('slot_list')).slots).toHaveLength(4)
})

describe('repo-names settings file reader', () => {
  it('reads AGENT_LOOP_CONFIG_REPO_OLD and AGENT_LOOP_CONFIG_REPO_NEW from AGENT_LOOP_SETTINGS and fails when missing', async () => {
    const { mkdtempSync, rmSync, writeFileSync } = await import('node:fs')
    const { tmpdir } = await import('node:os')
    const { join } = await import('node:path')
    const { repoKey, otherIssueName } = await import('../src/repo-names.js')

    const dir = mkdtempSync(join(tmpdir(), 'repo-names-settings-'))
    const settingsFile = join(dir, 'settings.env')
    writeFileSync(
      settingsFile,
      'AGENT_LOOP_CONFIG_REPO_OLD=test-org/old-cfg\nAGENT_LOOP_CONFIG_REPO_NEW=test-org/new-cfg\n',
    )

    const prevOld = process.env['AGENT_LOOP_CONFIG_REPO_OLD']
    const prevNew = process.env['AGENT_LOOP_CONFIG_REPO_NEW']
    const prevSettings = process.env['AGENT_LOOP_SETTINGS']
    delete process.env['AGENT_LOOP_CONFIG_REPO_OLD']
    delete process.env['AGENT_LOOP_CONFIG_REPO_NEW']
    process.env['AGENT_LOOP_SETTINGS'] = settingsFile
    try {
      expect(repoKey('test-org/old-cfg')).toBe('test-org/new-cfg')
      expect(otherIssueName('test-org/new-cfg#9')).toBe('test-org/old-cfg#9')

      const missingFile = join(dir, 'missing.env')
      process.env['AGENT_LOOP_SETTINGS'] = missingFile
      expect(() => repoKey('test-org/old-cfg')).toThrow(
        new RegExp(`AGENT_LOOP_CONFIG_REPO_OLD.*${missingFile.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}`),
      )
    } finally {
      if (prevOld === undefined) delete process.env['AGENT_LOOP_CONFIG_REPO_OLD']
      else process.env['AGENT_LOOP_CONFIG_REPO_OLD'] = prevOld
      if (prevNew === undefined) delete process.env['AGENT_LOOP_CONFIG_REPO_NEW']
      else process.env['AGENT_LOOP_CONFIG_REPO_NEW'] = prevNew
      if (prevSettings === undefined) delete process.env['AGENT_LOOP_SETTINGS']
      else process.env['AGENT_LOOP_SETTINGS'] = prevSettings
      rmSync(dir, { recursive: true, force: true })
    }
  })
})

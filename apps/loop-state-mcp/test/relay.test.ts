import { describe, expect, it } from 'vitest'

import { AFK_THREAD, AQUILA_THREAD, MINUTE, text, world } from './helpers.js'

// argus#228 item 1: a relay queue held in loop-state. The exhosta owner chat appends a line
// while HSTB is away; the HSTB tick reads it on return and drains it once acted on. Reading
// never drains, so a tick that dies between reading and acting leaves the line for the next.

const OWNER_EXHOSTA = 'thread-owner-chat-exhosta'
const STRAY = 'thread-stray'
const ISSUE = 'acme-org/argus#228'
const tick = (thread_id: string) => ({ thread_id, directives_version: 'v1', needs_owner: [] as string[] })

/** A world with the exhosta owner chat registered, talking as itself. */
async function withexhostaChat() {
  const w = world()
  const aquila = await w.as('direction', AQUILA_THREAD)
  await aquila.ok('owner_turn', { caller_thread_id: AQUILA_THREAD })
  await aquila.ok('owner_thread_set', { host: 'exhosta', thread_id: OWNER_EXHOSTA, caller_thread_id: AQUILA_THREAD })
  const exhosta = await w.as('direction', OWNER_EXHOSTA)
  const afk = await w.as('afk', AFK_THREAD)
  return { ...w, aquila, exhosta, afk }
}

describe('the relay queue (argus#228)', () => {
  it('the exhosta owner chat appends, the HSTB tick reads and drains', async () => {
    const { exhosta, afk } = await withexhostaChat()

    const appended = await exhosta.ok('relay_append', {
      text: 'Owner said: file it as gate_only, quote in the issue.',
      issue: ISSUE,
      caller_thread_id: OWNER_EXHOSTA,
    })
    expect(appended.entry).toMatchObject({ from_thread_id: OWNER_EXHOSTA, text: expect.stringContaining('gate_only'), issue: ISSUE })

    const read = await afk.ok('relay_read')
    expect(read.relay).toEqual([appended.entry])

    expect((await afk.ok('relay_read')).relay).toEqual([appended.entry])

    const drained = await afk.ok('relay_drain', { caller_thread_id: AFK_THREAD })
    expect(drained.drained).toEqual([appended.entry.id])
    expect((await afk.ok('relay_read')).relay).toEqual([])
  })

  it('the direction lease holder may append too', async () => {
    const { aquila, afk } = await withexhostaChat()
    const appended = await aquila.ok('relay_append', { text: 'from the tick thread', caller_thread_id: AQUILA_THREAD })
    expect((await afk.ok('relay_read')).relay).toEqual([appended.entry])
    expect(appended.entry.issue).toBeNull()
  })

  it('is offered to the afk and direction roles, and append to direction only', async () => {
    const { as } = world()
    expect(await (await as('direction')).tools()).toEqual(expect.arrayContaining(['relay_append', 'relay_read', 'relay_drain']))
    const afkTools = await (await as('afk')).tools()
    expect(afkTools).toEqual(expect.arrayContaining(['relay_read', 'relay_drain']))
    expect(afkTools).not.toContain('relay_append')
    const workerTools = await (await as('worker')).tools()
    expect(workerTools).not.toContain('relay_append')
    expect(workerTools).not.toContain('relay_read')
    expect(workerTools).not.toContain('relay_drain')
  })

  it('a stray direction thread cannot append, and names the holder', async () => {
    const { as, afk } = await withexhostaChat()
    const stray = await as('direction', STRAY)
    const result = await stray.call('relay_append', { text: 'not mine to say', caller_thread_id: STRAY })
    expect(result.isError).toBe(true)
    expect(text(result)).toContain(AQUILA_THREAD)
    expect((await afk.ok('relay_read')).relay).toEqual([])
  })

  it('an append names its caller_thread_id', async () => {
    const { as } = await withexhostaChat()
    // No thread header either: with one, the header is the caller (argus#51), which is the point of it.
    const headerless = await as('direction')
    const result = await headerless.call('relay_append', { text: 'no caller named' })
    expect(result.isError).toBe(true)
    expect(text(result)).toMatch(/caller_thread_id/)
  })

  it('refuses a blank line and a malformed issue', async () => {
    const { exhosta, afk } = await withexhostaChat()
    expect((await exhosta.call('relay_append', { text: '  ', caller_thread_id: OWNER_EXHOSTA })).isError).toBe(true)
    const bad = await exhosta.call('relay_append', { text: 'x', issue: 'not-an-issue', caller_thread_id: OWNER_EXHOSTA })
    expect(bad.isError).toBe(true)
    expect(text(bad)).toMatch(/owner\/repo#number/)
    expect((await afk.ok('relay_read')).relay).toEqual([])
  })

  it('only the lease holder of the role drains: the owner chat and a stray cannot', async () => {
    const { exhosta, afk, as } = await withexhostaChat()
    const appended = await exhosta.ok('relay_append', { text: 'wait for the tick', caller_thread_id: OWNER_EXHOSTA })

    const byOwnerChat = await exhosta.call('relay_drain', { caller_thread_id: OWNER_EXHOSTA })
    expect(byOwnerChat.isError).toBe(true)
    expect(text(byOwnerChat)).toContain(AQUILA_THREAD)

    const stray = await as('afk', STRAY)
    const byStray = await stray.call('relay_drain', { caller_thread_id: STRAY })
    expect(byStray.isError).toBe(true)
    expect(text(byStray)).toContain(AFK_THREAD)

    expect((await afk.ok('relay_read')).relay).toEqual([appended.entry])
  })

  it('the direction holder may drain as well as the afk holder', async () => {
    const { exhosta, aquila } = await withexhostaChat()
    await exhosta.ok('relay_append', { text: 'for Aquila', caller_thread_id: OWNER_EXHOSTA })
    expect((await aquila.ok('relay_drain', { caller_thread_id: AQUILA_THREAD })).drained).toHaveLength(1)
  })

  it('draining by id drains only those entries, oldest first', async () => {
    const { exhosta, afk } = await withexhostaChat()
    const first = (await exhosta.ok('relay_append', { text: 'one', caller_thread_id: OWNER_EXHOSTA })).entry
    const second = (await exhosta.ok('relay_append', { text: 'two', caller_thread_id: OWNER_EXHOSTA })).entry
    const third = (await exhosta.ok('relay_append', { text: 'three', caller_thread_id: OWNER_EXHOSTA })).entry

    const drained = await afk.ok('relay_drain', { ids: [second.id, first.id], caller_thread_id: AFK_THREAD })
    expect(drained.drained).toEqual([first.id, second.id])
    expect((await afk.ok('relay_read')).relay).toEqual([third])

    expect((await afk.ok('relay_drain', { ids: [first.id, 9999], caller_thread_id: AFK_THREAD })).drained).toEqual([])
    expect((await afk.ok('relay_read')).relay).toEqual([third])
  })

  it('an append between ticks is a change the afk gate reports', async () => {
    const { exhosta, afk } = await withexhostaChat()
    await afk.ok('status_tick', tick(AFK_THREAD))
    await exhosta.ok('relay_append', { text: 'while you were away', caller_thread_id: OWNER_EXHOSTA })

    const gate = await afk.ok('tick_gate', tick(AFK_THREAD))
    expect(gate.changed).toBe(true)
    expect(gate.reasons).toContain('relay_appended')
  })

  it('entries keep their order and survive a restart', async () => {
    const { exhosta, afk, as, restart, clock } = await withexhostaChat()
    await exhosta.ok('relay_append', { text: 'one', caller_thread_id: OWNER_EXHOSTA })
    clock.advance(MINUTE)
    const second = (await exhosta.ok('relay_append', { text: 'two', caller_thread_id: OWNER_EXHOSTA })).entry
    expect(second.at).toBe(clock.iso())

    restart()
    const afkAfter = await as('afk', AFK_THREAD)
    expect((await afkAfter.ok('relay_read')).relay.map((entry: { text: string }) => entry.text)).toEqual(['one', 'two'])
    void afk
  })
})

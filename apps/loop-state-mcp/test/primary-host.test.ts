import { describe, expect, it } from 'vitest'

import { AFK_THREAD, AQUILA_THREAD, MINUTE, TOKENS, text, world } from './helpers.js'

/**
 * argus#1046: a exhosta thread that is a lease's primary follows the primary's wake path, and
 * a lease remembers its primary's host so a new thread on that host can reclaim it.
 */
const EXHOSTA_AFK = 'thread-afk-exhosta-primary'
const EXHOSTA_AFK_NEXT = 'thread-afk-exhosta-next'
const WSL_AFK_NEXT = 'thread-afk-hstb-next'
const EXHOSTA_OTHER = 'thread-afk-exhosta-other'

const modelTick = (thread_id: string, extra: Record<string, unknown> = {}) => ({
  thread_id,
  directives_version: 'v1',
  needs_owner: [] as string[],
  ...extra,
})

const check = (thread_id: string, extra: Record<string, unknown> = {}) => ({
  role: 'afk',
  host: 'exhosta',
  thread_id,
  directives_version: 'v1',
  needs_owner: [] as string[],
  window_used_percent: 20,
  takeable: 0,
  ...extra,
})

/** The owner moved the afk lease to a exhosta thread, which then ticked once with cap 2. */
async function exhostaPrimary() {
  const w = world({ leases: {} })
  const afk = await w.as('afk')
  const aquila = await w.as('direction')
  await aquila.ok('lease_move', { role: 'afk', to_thread_id: EXHOSTA_AFK, host: 'exhosta' })
  await afk.ok('status_tick', modelTick(EXHOSTA_AFK, { slot_cap: 2, window_used_percent: 20 }))
  const wake = (body: Record<string, unknown>) => w.post('/wake/check', body, TOKENS.afk)
  return { ...w, afk, aquila, wake }
}

describe('a exhosta primary that holds the lease is woken as a primary', () => {
  it('wakes for a free slot, not on the standby cadence', async () => {
    const { wake } = await exhostaPrimary()
    expect((await wake(check(EXHOSTA_AFK, { takeable: 3 }))).body).toEqual({ wake: true, reason: 'free_slot', recorded: false })
  })

  it('wakes for a pending approval', async () => {
    const { wake, afk } = await exhostaPrimary()
    await afk.ok('slot_start', { issue: 'deanjstone/argus#9', thread_id: 'worker-9', host: 'exhosta', caller_thread_id: EXHOSTA_AFK })
    await afk.ok('status_tick', modelTick(EXHOSTA_AFK, { slot_cap: 2, window_used_percent: 20, pending_approvals: { 'deanjstone/argus#9': 1 } }))
    expect((await wake(check(EXHOSTA_AFK))).body).toEqual({ wake: true, reason: 'pending_approvals', recorded: false })
  })

  it('wakes when the gate inputs changed, and records a quiet tick otherwise', async () => {
    const { wake } = await exhostaPrimary()
    expect((await wake(check(EXHOSTA_AFK, { directives_version: 'v2' }))).body.reason).toBe('changed:directives')
    const quiet = await world({ leases: {} })
    const afk = await quiet.as('afk')
    await (await quiet.as('direction')).ok('lease_move', { role: 'afk', to_thread_id: EXHOSTA_AFK, host: 'exhosta' })
    await afk.ok('status_tick', modelTick(EXHOSTA_AFK, { slot_cap: 2, window_used_percent: 20 }))
    expect((await quiet.post('/wake/check', check(EXHOSTA_AFK), TOKENS.afk)).body).toEqual({ wake: false, reason: 'quiet', recorded: true })
  })

  it('wakes on the heartbeat once the model has recorded no tick for 4 h', async () => {
    const { wake, clock } = await exhostaPrimary()
    clock.advance(4 * 60 * MINUTE)
    expect((await wake(check(EXHOSTA_AFK))).body).toMatchObject({ wake: true, reason: 'heartbeat' })
  })

  it('wakes direction for an outage as a primary', async () => {
    const w = world({ leases: { afk: AFK_THREAD } })
    const aquila = await w.as('direction')
    await aquila.ok('lease_move', { role: 'direction', to_thread_id: EXHOSTA_AFK, host: 'exhosta' })
    await aquila.ok('status_tick', modelTick(EXHOSTA_AFK, { window_used_percent: 20 }))
    const afk = await w.as('afk')
    await afk.ok('status_tick', modelTick(AFK_THREAD, { slot_cap: 1 }))
    w.clock.advance(70 * MINUTE)
    const body = { ...check(EXHOSTA_AFK), role: 'direction' }
    delete (body as Record<string, unknown>).takeable
    expect((await w.post('/wake/check', body, TOKENS.direction)).body).toEqual({ wake: true, reason: 'outage_opened', recorded: false })
  })
})

describe('a exhosta thread that is not the primary keeps the standby path', () => {
  it('a non-primary holder gets standby_cadence, not free_slot', async () => {
    const { wake, afk, clock } = await exhostaPrimary()
    clock.advance(70 * MINUTE)
    await afk.ok('lease_failover', { role: 'afk', to_thread_id: EXHOSTA_OTHER, from_thread_id: EXHOSTA_AFK })
    expect((await wake(check(EXHOSTA_OTHER, { takeable: 3 }))).body).toEqual({ wake: true, reason: 'standby_cadence', recorded: false })
    await afk.ok('status_tick', modelTick(EXHOSTA_OTHER))
    clock.advance(10 * MINUTE)
    expect((await wake(check(EXHOSTA_OTHER, { takeable: 3 }))).body).toEqual({ wake: false, reason: 'standby_waiting', recorded: false })
  })

  it('a non-primary non-holder is primary_alive while the primary lives', async () => {
    const { wake } = await exhostaPrimary()
    expect((await wake(check(EXHOSTA_OTHER, { takeable: 3 }))).body).toEqual({ wake: false, reason: 'primary_alive', recorded: false })
  })
})

describe('primary_host', () => {
  it('is set by lease_move from the host given, and shown in lease_read', async () => {
    const w = world({ leases: {} })
    const aquila = await w.as('direction')
    await aquila.ok('lease_move', { role: 'afk', to_thread_id: EXHOSTA_AFK, host: 'exhosta' })
    await aquila.ok('lease_move', { role: 'direction', to_thread_id: AQUILA_THREAD, host: 'hstb' })
    const { leases } = await aquila.ok('lease_read')
    expect(leases.afk).toMatchObject({ thread_id: EXHOSTA_AFK, primary_thread_id: EXHOSTA_AFK, primary_host: 'exhosta' })
    expect(leases.direction).toMatchObject({ primary_host: 'hstb' })
  })

  it('is null when lease_move is given no host, and refuses an unknown host', async () => {
    const w = world({ leases: {} })
    const aquila = await w.as('direction')
    await aquila.ok('lease_move', { role: 'afk', to_thread_id: AFK_THREAD })
    expect((await aquila.ok('lease_read')).leases.afk.primary_host).toBeNull()
    const bad = await aquila.call('lease_move', { role: 'direction', to_thread_id: AQUILA_THREAD, host: 'mars' })
    expect(bad.isError).toBe(true)
  })

  it('survives a failover', async () => {
    const { afk, clock } = await exhostaPrimary()
    clock.advance(70 * MINUTE)
    await afk.ok('lease_failover', { role: 'afk', to_thread_id: EXHOSTA_OTHER, from_thread_id: EXHOSTA_AFK })
    expect((await afk.ok('lease_read')).leases.afk).toMatchObject({ thread_id: EXHOSTA_OTHER, primary_host: 'exhosta' })
  })
})

describe('lease_reclaim by host', () => {
  async function wslHeldByexhosta() {
    const w = world({ leases: {} })
    const afk = await w.as('afk')
    const aquila = await w.as('direction')
    await aquila.ok('lease_move', { role: 'afk', to_thread_id: AFK_THREAD, host: 'hstb' })
    await afk.ok('status_tick', modelTick(AFK_THREAD, { slot_cap: 1 }))
    w.clock.advance(70 * MINUTE)
    await afk.ok('lease_failover', { role: 'afk', to_thread_id: EXHOSTA_AFK, from_thread_id: AFK_THREAD })
    return { ...w, afk, aquila }
  }

  it('hands the lease to a new thread on the primary host and records it as primary', async () => {
    const { afk } = await wslHeldByexhosta()
    const back = await afk.ok('lease_reclaim', { role: 'afk', to_thread_id: WSL_AFK_NEXT, from_thread_id: EXHOSTA_AFK, host: 'hstb' })
    expect(back.lease).toMatchObject({ thread_id: WSL_AFK_NEXT, primary_thread_id: WSL_AFK_NEXT, primary_host: 'hstb' })
    expect((await afk.ok('lease_read')).leases.afk).toMatchObject({ thread_id: WSL_AFK_NEXT, primary_thread_id: WSL_AFK_NEXT })
  })

  it('refuses a new thread named from the other host, and a new thread with no host', async () => {
    const { afk } = await wslHeldByexhosta()
    const wrongHost = await afk.call('lease_reclaim', { role: 'afk', to_thread_id: EXHOSTA_AFK_NEXT, from_thread_id: EXHOSTA_AFK, host: 'exhosta' })
    expect(wrongHost.isError).toBe(true)
    expect(text(wrongHost)).toMatch(/primary/)
    const noHost = await afk.call('lease_reclaim', { role: 'afk', to_thread_id: WSL_AFK_NEXT, from_thread_id: EXHOSTA_AFK })
    expect(noHost.isError).toBe(true)
    expect((await afk.ok('lease_read')).leases.afk.thread_id).toBe(EXHOSTA_AFK)
  })

  it('refuses a new thread when the lease records no primary_host', async () => {
    const w = world()
    const afk = await w.as('afk')
    await afk.ok('status_tick', modelTick(AFK_THREAD, { slot_cap: 1 }))
    w.clock.advance(70 * MINUTE)
    await afk.ok('lease_failover', { role: 'afk', to_thread_id: EXHOSTA_AFK, from_thread_id: AFK_THREAD })
    const result = await afk.call('lease_reclaim', { role: 'afk', to_thread_id: WSL_AFK_NEXT, from_thread_id: EXHOSTA_AFK, host: 'hstb' })
    expect(result.isError).toBe(true)
  })

  it('keeps the exact-id path working, with or without a host', async () => {
    const { afk } = await wslHeldByexhosta()
    const back = await afk.ok('lease_reclaim', { role: 'afk', to_thread_id: AFK_THREAD, from_thread_id: EXHOSTA_AFK })
    expect(back.lease).toMatchObject({ thread_id: AFK_THREAD, primary_thread_id: AFK_THREAD, primary_host: 'hstb' })
  })

  it('stops the reclaimed new thread being woken as a stranger, and wakes the new host thread to reclaim', async () => {
    const { post, afk } = await wslHeldByexhosta()
    const body = { role: 'afk', host: 'hstb', thread_id: WSL_AFK_NEXT, directives_version: 'v1', needs_owner: [], window_used_percent: 20, takeable: 0 }
    expect((await post('/wake/check', body, TOKENS.afk)).body).toMatchObject({ wake: false, reason: 'not_holder' })
    await afk.ok('lease_reclaim', { role: 'afk', to_thread_id: WSL_AFK_NEXT, from_thread_id: EXHOSTA_AFK, host: 'hstb' })
    expect((await post('/wake/check', body, TOKENS.afk)).body.wake).toBe(true)
  })
})

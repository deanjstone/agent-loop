import { describe, expect, it } from 'vitest'

import { AFK_THREAD, AQUILA_THREAD, TOKENS, world } from './helpers.js'

/**
 * example_conf#1366: a thread starts slots only on its own host. With the total cap not reached but
 * the waker's own host at its `host_caps` entry, the free slot belongs to the other host, so a
 * `free_slot` wake would run the whole checklist and start nothing. That holds for a exhosta holder; the hstb
 * holder also fills exhosta slots (argus#58, pinned in wake.test.ts).
 */
const EXHOSTA_AFK = 'thread-afk-exhosta-primary'

const modelTick = (thread_id: string, extra: Record<string, unknown> = {}) => ({
  thread_id,
  directives_version: 'v1',
  needs_owner: [] as string[],
  ...extra,
})

const check = (host: 'hstb' | 'exhosta', thread_id: string, extra: Record<string, unknown> = {}) => ({
  role: 'afk',
  host,
  thread_id,
  directives_version: 'v1',
  needs_owner: [] as string[],
  window_used_percent: 20,
  takeable: 3,
  ...extra,
})

/** Total cap 2, one exhosta slot running: exhosta used 1, hstb used 0. */
async function oneexhostaSlotRunning(hostCaps: { hstb: number; exhosta: number }, holder: { thread: string; host: 'hstb' | 'exhosta' }) {
  const w = world(holder.host === 'exhosta' ? { leases: {} } : {})
  const afk = await w.as('afk')
  const aquila = await w.as('direction')
  if (holder.host === 'exhosta') await aquila.ok('lease_move', { role: 'afk', to_thread_id: holder.thread, host: 'exhosta' })
  const tick = () => modelTick(holder.thread, { slot_cap: 2, host_caps: hostCaps, window_used_percent: 20 })
  await afk.ok('status_tick', tick())
  if (holder.host === 'hstb') await aquila.ok('status_tick', modelTick(AQUILA_THREAD, { window_used_percent: 20 }))
  await afk.ok('slot_start', { issue: 'deanjstone/exhosta#400', thread_id: 'worker-400', host: 'exhosta', caller_thread_id: holder.thread })
  await afk.ok('status_tick', tick())
  const wake = (body: Record<string, unknown>) => w.post('/wake/check', body, TOKENS.afk)
  return { ...w, wake }
}

describe('POST /wake/check: free_slot needs room on the waking thread host', () => {
  it('a exhosta holder at exhosta 1/1 is not woken while only hstb (0/2) has room', async () => {
    const { wake } = await oneexhostaSlotRunning({ hstb: 2, exhosta: 1 }, { thread: EXHOSTA_AFK, host: 'exhosta' })
    expect((await wake(check('exhosta', EXHOSTA_AFK))).body).toEqual({ wake: false, reason: 'quiet', recorded: true })
  })

  it('the same state wakes a hstb holder, whose own host has room', async () => {
    const { wake } = await oneexhostaSlotRunning({ hstb: 2, exhosta: 1 }, { thread: AFK_THREAD, host: 'hstb' })
    expect((await wake(check('hstb', AFK_THREAD))).body).toEqual({ wake: true, reason: 'free_slot', recorded: false })
  })

  it('a exhosta holder with room under its own cap (exhosta 1/2) is woken', async () => {
    const { wake } = await oneexhostaSlotRunning({ hstb: 2, exhosta: 2 }, { thread: EXHOSTA_AFK, host: 'exhosta' })
    expect((await wake(check('exhosta', EXHOSTA_AFK))).body).toEqual({ wake: true, reason: 'free_slot', recorded: false })
  })

  it('a host with no entry in host_caps is bounded by the total cap only', async () => {
    const { wake } = await oneexhostaSlotRunning({ hstb: 2 } as { hstb: number; exhosta: number }, { thread: EXHOSTA_AFK, host: 'exhosta' })
    expect((await wake(check('exhosta', EXHOSTA_AFK))).body).toEqual({ wake: true, reason: 'free_slot', recorded: false })
  })
})

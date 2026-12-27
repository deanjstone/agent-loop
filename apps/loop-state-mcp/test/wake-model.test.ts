import { describe, expect, it } from 'vitest'

import { openStore, type Store } from '../src/store.js'

import { AQUILA_THREAD, MINUTE, testClock } from './helpers.js'

/**
 * An exhaustive check of which thread the `afk` wake goes to, run against the real store on a real SQLite db. Five
 * fixes changed this one decision (f1bed5b9, 700b5ed0, argus#57, 87513abb, argus#58), each for one arrangement of
 * holder, host and slots that the examples had missed. Here every arrangement in a small world is built, both
 * pollers ask `wake_check` once, and the answers must match the rule as the README states it.
 * `verify-loop-state-slots` in `.claude/skills/` says how to read a failure.
 */

const HSTB = 'thread-afk-hstb'
const EXHOSTA = 'thread-afk-exhosta'
const TOTAL_CAP = 2
const HOST_CAPS = { hstb: 1, exhosta: 1 } as const
const HSTB_ISSUE = 'o/work#1'
const EXHOSTA_ISSUE = 'o/work#9'

/** Who holds the afk lease: the HSTB primary with a exhosta standby beside it, or a exhosta thread that is the primary. */
const HOLDERS = ['hstb-primary', 'exhosta-primary'] as const
/** The one exhosta slot: none, running, parked on a question, parked on an approval prompt, or un-parked. */
const EXHOSTA_SLOTS = ['none', 'running', 'parked', 'parked-on-prompt', 'ready'] as const
/** What the holder's last tick wrote in `errors`. */
const ERRORS = {
  none: [],
  'drain-left names the exhosta slot': [`drain-left: ${EXHOSTA_ISSUE} exhosta not reachable`],
  'drain-left names another issue': ['drain-left: o/work#90 exhosta not reachable'],
  'a line that only mentions exhosta': [`t3 link to exhosta slow, ${EXHOSTA_ISSUE} read late`],
} as const
type ErrorKind = keyof typeof ERRORS

interface World {
  holder: (typeof HOLDERS)[number]
  /** The holder has ticked just now, or has been silent past two cadences and the grace. */
  holderAlive: boolean
  hstbRunning: boolean
  exhostaSlot: (typeof EXHOSTA_SLOTS)[number]
  errors: ErrorKind
  takeable: number
}

const describeWorld = (world: World) =>
  [
    `holder: ${world.holder}, ${world.holderAlive ? 'alive' : 'silent for 70 min'}`,
    `hstb slot: ${world.hstbRunning ? 'running' : 'none'} (cap ${HOST_CAPS.hstb})`,
    `exhosta slot: ${world.exhostaSlot} (cap ${HOST_CAPS.exhosta})`,
    `holder's last tick errors: ${world.errors}`,
    `takeable: ${world.takeable}`,
  ].join('\n  ')

function* worlds(): Generator<World> {
  for (const holder of HOLDERS)
    for (const holderAlive of [true, false])
      for (const hstbRunning of [false, true])
        for (const exhostaSlot of EXHOSTA_SLOTS)
          for (const errors of Object.keys(ERRORS) as ErrorKind[])
            for (const takeable of [0, 1]) yield { holder, holderAlive, hstbRunning, exhostaSlot, errors, takeable }
}

function build(world: World): { store: Store; holderThread: string } {
  const clock = testClock()
  const store = openStore({ path: ':memory:', now: clock.now, warn: () => {} })
  const holderThread = world.holder === 'hstb-primary' ? HSTB : EXHOSTA
  const holderHost = world.holder === 'hstb-primary' ? 'hstb' : 'exhosta'
  store.leaseMove('direction', { role: 'afk', to_thread_id: holderThread, host: holderHost })
  store.leaseMove('direction', { role: 'direction', to_thread_id: AQUILA_THREAD })
  const tick = (extra: Record<string, unknown> = {}) =>
    store.statusTick('afk', {
      thread_id: holderThread,
      directives_version: 'v1',
      needs_owner: [],
      total_cap: TOTAL_CAP,
      host_caps: { ...HOST_CAPS },
      window_used_percent: 20,
      ...extra,
    })
  tick()
  const caller = { caller_thread_id: holderThread }
  if (world.hstbRunning) store.slotStart('afk', HSTB_ISSUE, 'worker-1', 'hstb', holderThread)
  if (world.exhostaSlot !== 'none') {
    store.slotStart('afk', EXHOSTA_ISSUE, 'worker-9', 'exhosta', holderThread)
    if (world.exhostaSlot === 'parked-on-prompt') tick({ pending_approvals: { [EXHOSTA_ISSUE]: 1 } })
    if (world.exhostaSlot !== 'running') store.slotPark('afk', EXHOSTA_ISSUE, 'model', caller)
    if (world.exhostaSlot === 'ready') store.slotUnpark('direction', EXHOSTA_ISSUE, 'answered')
  }
  // The holder's last model tick: it has seen every slot change above, and carries the errors under test.
  tick({ errors: [...ERRORS[world.errors]] })
  if (!world.holderAlive) clock.advance(70 * MINUTE)
  return { store, holderThread }
}

const poll = (store: Store, host: 'hstb' | 'exhosta', thread_id: string, takeable: number) =>
  store.wakeCheck('afk', { role: 'afk', host, thread_id, directives_version: 'v1', needs_owner: [], window_used_percent: 20, takeable }).reason

/** The slots holding a place per host: a running slot, and one parked on an approval prompt. */
function placed(world: World): { hstb: number; exhosta: number } {
  return { hstb: world.hstbRunning ? 1 : 0, exhosta: world.exhostaSlot === 'running' || world.exhostaSlot === 'parked-on-prompt' ? 1 : 0 }
}

/** Whether the holder could start a takeable issue: room under the total cap, and on a host it may start on. */
function holderHasRoom(world: World): boolean {
  const used = placed(world)
  if (world.takeable === 0 || used.hstb + used.exhosta >= TOTAL_CAP) return false
  // The HSTB holder also fills exhosta slots through the linked environment (argus#58); a exhosta holder starts
  // slots only on its own host (example_conf#1366).
  const startsOn = world.holder === 'hstb-primary' ? (['hstb', 'exhosta'] as const) : (['exhosta'] as const)
  return startsOn.some((host) => used[host] < HOST_CAPS[host])
}

/** What the exhosta standby must be told. It exists only beside a HSTB primary. */
function standbyAnswer(world: World): string {
  if (!world.holderAlive) return 'failover'
  // Only a running worker has a report to settle, and only when the holder says it could not reach it (argus#57).
  return world.exhostaSlot === 'running' && world.errors === 'drain-left names the exhosta slot' ? 'drain' : 'primary_alive'
}

/** Checks one world. Returns the broken rule, or null. */
function check(world: World): string | null {
  if (world.holder === 'hstb-primary') {
    const { store } = build(world)
    try {
      const told = poll(store, 'exhosta', EXHOSTA, world.takeable)
      const want = standbyAnswer(world)
      if (told !== want) return `the exhosta standby is told ${told}, but the rule says ${want}`
    } finally {
      store.close()
    }
  }
  // A silent holder is not polling; its wake is the standby's failover above.
  if (!world.holderAlive) return null
  const { store, holderThread } = build(world)
  try {
    const told = poll(store, world.holder === 'hstb-primary' ? 'hstb' : 'exhosta', holderThread, world.takeable)
    const wantsSlot = holderHasRoom(world)
    if (wantsSlot && told !== 'free_slot') return `the holder has room to start a takeable issue but is told ${told}, not free_slot`
    if (!wantsSlot && told !== 'quiet') return `the holder cannot start anything and nothing changed, but is told ${told}, not quiet`
    return null
  } finally {
    store.close()
  }
}

const explain = (world: World) => {
  const broken = check(world)
  return broken === null ? 'none' : `${broken}\n  ${describeWorld(world)}`
}

const base: World = { holder: 'hstb-primary', holderAlive: true, hstbRunning: false, exhostaSlot: 'none', errors: 'none', takeable: 0 }

describe('afk wake targeting', () => {
  it('replays argus#57: a live HSTB holder drains a running exhosta slot itself, so the standby is not woken', () => {
    expect(explain({ ...base, exhostaSlot: 'running' })).toBe('none')
  })

  it('replays 87513abb: a tick error that only mentions exhosta is no drain hand-off', () => {
    expect(explain({ ...base, exhostaSlot: 'running', errors: 'a line that only mentions exhosta' })).toBe('none')
  })

  it('replays argus#58: the HSTB holder is woken for a free exhosta slot while HSTB is full', () => {
    expect(explain({ ...base, hstbRunning: true, takeable: 1 })).toBe('none')
  })

  it('replays f1bed5b9: a exhosta holder is not woken for room that only HSTB has', () => {
    expect(explain({ ...base, holder: 'exhosta-primary', exhostaSlot: 'running', takeable: 1 })).toBe('none')
  })

  it('replays example_conf#1357: a exhosta slot parked on an approval prompt leaves no free exhosta slot to wake for', () => {
    expect(explain({ ...base, hstbRunning: true, exhostaSlot: 'parked-on-prompt', takeable: 1 })).toBe('none')
  })

  it('answers every arrangement of holder, liveness, slots, tick errors and takeable by the rule', () => {
    const broken = [...worlds()].map(explain).filter((answer) => answer !== 'none')
    expect(broken.slice(0, 3).join('\n\n') || 'none').toBe('none')
    expect([...worlds()].length).toBe(320)
  })
})

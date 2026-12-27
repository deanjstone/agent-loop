// A stand-in notice board for tests/notice_board_session.bats. Listens on a free
// loopback port, writes the port to $STUB_DIR/port, logs every request as a JSON
// line to $STUB_DIR/requests.log, and answers from $STUB_DIR/responses.json:
// { "POST /claim": { "status": 200, "body": {...}, "delayMs": 0 } }. Unlisted routes get 404.
// Each request is logged exactly once: when its body has fully arrived, or, if the client hung
// up first, as {"aborted": true, "body": null}. An aborted entry is not a request with no body.
// Each entry also records when the request arrived and from which client port, so a failing test's
// log dump can tell this test's two claims apart from anything else that reached the port.
// delayMs may be an array, one entry per request to that route; the last repeats.
// The board lives under $STUB_PREFIX (a per-test random path, part of NOTICE_BOARD_URL), and routes
// are logged without it. A request outside the prefix did not come from this test: another process
// on a shared runner probing loopback ports (example_conf#623). It goes to foreign.log and gets 404.
import { appendFileSync, readFileSync, writeFileSync } from 'node:fs'
import { createServer } from 'node:http'
import { join } from 'node:path'

const dir = process.env.STUB_DIR
const prefix = process.env.STUB_PREFIX ?? ''
const served = new Map()

const append = (file, entry) => appendFileSync(join(dir, file), `${JSON.stringify(entry)}\n`)

const server = createServer((request, response) => {
  let body = ''
  let ended = false
  const ours = request.url.startsWith(`${prefix}/`)
  const route = `${request.method} ${ours ? request.url.slice(prefix.length) : request.url}`
  const authorization = request.headers.authorization ?? null
  const client = { at: new Date().toISOString(), clientPort: request.socket.remotePort }
  const log = (entry) => append(ours ? 'requests.log' : 'foreign.log', entry)
  request.on('data', (chunk) => (body += chunk))
  request.on('close', () => {
    if (!ended) log({ route, authorization, ...client, aborted: true, body: null })
  })
  request.on('end', () => {
    ended = true
    if (!ours) {
      log({ route, authorization, ...client, aborted: false, bodyBytes: body.length })
      response.writeHead(404, { 'content-type': 'application/json' })
      return response.end('{"error":"not found"}')
    }
    log({ route, authorization, ...client, aborted: false, body: body ? JSON.parse(body) : null })
    const responses = JSON.parse(readFileSync(join(dir, 'responses.json'), 'utf8'))
    const reply = responses[route] ?? { status: 404, body: { error: 'not found' } }
    const count = served.get(route) ?? 0
    served.set(route, count + 1)
    const delays = [reply.delayMs ?? 0].flat()
    setTimeout(() => {
      response.writeHead(reply.status, { 'content-type': 'application/json' })
      response.end(JSON.stringify(reply.body))
    }, delays[Math.min(count, delays.length - 1)])
  })
})

server.listen(0, '127.0.0.1', () => writeFileSync(join(dir, 'port'), String(server.address().port)))

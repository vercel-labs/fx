import assert from 'node:assert/strict'
import { once } from 'node:events'
import { createServer } from 'node:http'
import { test } from 'node:test'
import { createApp, defineEventHandler, toNodeListener } from 'h3'

test('closing the chat connection cancels the agent turn and its Gateway request', { timeout: 10000 }, async (t) => {
  const previousKey = process.env.AI_GATEWAY_API_KEY
  process.env.AI_GATEWAY_API_KEY = 'example-test-key'
  // Nitro provides defineEventHandler to server routes as a global.
  globalThis.defineEventHandler = defineEventHandler
  const { default: chat } = await import('./server/api/chat.post.js')
  // Nitro's Node presets serve h3 apps through toNodeListener.
  const app = createApp().use('/api/chat', chat)
  const server = createServer(toNodeListener(app)).listen(0, '127.0.0.1')
  await once(server, 'listening')
  t.after(() => {
    server.closeAllConnections()
    server.close()
    delete globalThis.defineEventHandler
    if (previousKey === undefined) delete process.env.AI_GATEWAY_API_KEY
    else process.env.AI_GATEWAY_API_KEY = previousKey
  })

  let gatewayAborted
  const aborted = new Promise((resolve) => { gatewayAborted = resolve })
  const fetch = globalThis.fetch
  t.mock.method(globalThis, 'fetch', async (input, init) => {
    const request = new Request(input, init)
    if (request.url !== 'https://ai-gateway.vercel.sh/v4/ai/language-model') return fetch(request)
    const stream = new ReadableStream({
      start(controller) {
        // Without this, a turn that missed the cancel keeps the test process alive.
        t.after(() => controller.error(new Error('test ended')))
        controller.enqueue(new TextEncoder().encode('data: {"type":"text-delta","delta":"Hello"}\n\n'))
        request.signal.addEventListener('abort', () => {
          gatewayAborted()
          controller.error(request.signal.reason)
        }, { once: true })
      },
    })
    return new Response(stream, { headers: { 'content-type': 'text/event-stream' } })
  })

  const client = new AbortController()
  const response = await globalThis.fetch(`http://127.0.0.1:${server.address().port}/api/chat`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ prompt: 'Hello' }), signal: client.signal,
  })
  assert.equal(response.status, 200)
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
  assert.deepEqual(await reader.read(), { value: 'Hello', done: false })
  client.abort()
  await aborted
})

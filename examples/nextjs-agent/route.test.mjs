import assert from 'node:assert/strict'
import { test } from 'node:test'
import { POST } from './app/api/chat/route.js'

test('aborting the chat request cancels the agent turn and its Gateway request', { timeout: 10000 }, async (t) => {
  const previousKey = process.env.AI_GATEWAY_API_KEY
  process.env.AI_GATEWAY_API_KEY = 'example-test-key'
  t.after(() => {
    if (previousKey === undefined) delete process.env.AI_GATEWAY_API_KEY
    else process.env.AI_GATEWAY_API_KEY = previousKey
  })
  let gatewayAborted
  const aborted = new Promise((resolve) => { gatewayAborted = resolve })
  t.mock.method(globalThis, 'fetch', async (request) => {
    assert.equal(request.url, 'https://ai-gateway.vercel.sh/v4/ai/language-model')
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
  const response = await POST(new Request('http://localhost/api/chat', {
    method: 'POST', body: JSON.stringify({ prompt: 'Hello' }), signal: client.signal,
  }))
  assert.equal(response.status, 200)
  const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
  assert.deepEqual(await reader.read(), { value: 'Hello', done: false })
  client.abort()
  await aborted
  assert.deepEqual(await reader.read(), { value: undefined, done: true })
})

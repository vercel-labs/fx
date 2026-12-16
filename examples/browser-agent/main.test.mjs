import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'
import { createContext, SourceTextModule, SyntheticModule } from 'node:vm'

const source = await readFile(new URL('./main.js', import.meta.url), 'utf8')
const html = await readFile(new URL('./index.html', import.meta.url), 'utf8')

async function page({ key = '', fail = false, stopReason = 'stop', duringFetch, hold = false } = {}) {
  const elements = Object.fromEntries(['form', '#send', '#stop', '#reply', '#status', '#api-key'].map(
    (name) => [name, { value: '', textContent: '', disabled: false }],
  ))
  elements['#api-key'].value = key
  elements['#send'].disabled = true
  elements['#stop'].disabled = true
  let submit
  let stop
  elements.form.addEventListener = (name, handler) => { if (name === 'submit') submit = handler }
  elements['#stop'].addEventListener = (name, handler) => { if (name === 'click') stop = handler }
  const control = { hold }
  let turnHeld
  const held = new Promise((resolve) => { turnHeld = resolve })
  const calls = []
  const agents = []
  const prompts = []
  const storage = { setItem() { assert.fail('Keys must not be saved') } }
  const context = createContext({
    URL,
    AbortController,
    document: { querySelector: (name) => elements[name] },
    window: { addEventListener() {} },
    localStorage: storage,
    sessionStorage: storage,
    FormData: class { get() { return 'hello' } },
    fetch: async (url, init) => {
      calls.push({ url, init })
      duringFetch?.(elements)
      if (fail) throw new Error(typeof fail === 'string' ? fail : 'Invalid key')
      return 'hello'
    },
  })
  const sdk = new SyntheticModule(['createFxEngine', 'supportsJspi'], function () {
    this.setExport('supportsJspi', () => true)
    this.setExport('createFxEngine', async (options) => {
      const agent = {
        options, closed: false,
        async close() { this.closed = true },
        // Ends like a libfx turn: an aborted signal ends the events and the result is cancelled.
        prompt(text, { signal } = {}) {
          prompts.push({ text, signal })
          let finish
          const ended = new Promise((resolve) => { finish = resolve })
          return {
            result: ended.then(() => ({ stopReason: signal?.aborted ? 'cancelled' : stopReason })),
            async *[Symbol.asyncIterator]() {
              try {
                if (signal?.aborted) return
                await options.fetch('https://ai-gateway.vercel.sh/v4/ai/language-model', {
                  method: 'POST', headers: { authorization: `Bearer ${options.apiKey}` },
                })
                yield { type: 'text_delta', delta: 'hello' }
                if (control.hold) {
                  await new Promise((resolve) => {
                    signal.addEventListener('abort', resolve, { once: true })
                    turnHeld()
                  })
                }
              } finally {
                finish()
              }
            },
          }
        },
      }
      agents.push(agent)
      return agent
    })
  }, { context })
  const model = new SyntheticModule(['model'], function () {
    this.setExport('model', 'test/model')
  }, { context })
  const module = new SourceTextModule(source, { context })
  await module.link((name) => name === 'libfx/browser' ? sdk : model)
  await module.evaluate()
  return {
    elements, calls, agents, prompts, control, held,
    submit() {
      assert.equal(elements['#send'].disabled, false, 'Send is disabled')
      return submit({ preventDefault() {} })
    },
    stop() {
      assert.equal(elements['#stop'].disabled, false, 'Stop is disabled')
      stop()
    },
  }
}

function assertIdle(app) {
  assert.equal(app.elements['#send'].disabled, false)
  assert.equal(app.elements['#stop'].disabled, true)
  assert.equal(app.elements['#api-key'].disabled, false)
}

test('a blank key keeps the free proxy and reuses the conversation', async () => {
  const app = await page()
  await app.submit()
  await app.submit()
  assert.equal(app.agents.length, 1)
  assert.equal(app.agents[0].options.apiKey, 'demo')
  assert.equal(app.calls[0].url, '/api/gateway?path=%2Fv4%2Fai%2Flanguage-model')
  assert.equal(app.elements['#reply'].value, 'hello')
})

test('an entered key goes directly to Gateway without touching the proxy', async () => {
  const app = await page({ key: '  test-user-key  ' })
  await app.submit()
  assert.equal(app.agents[0].options.apiKey, 'test-user-key')
  assert.equal(app.calls.length, 1)
  assert.equal(app.calls[0].url, 'https://ai-gateway.vercel.sh/v4/ai/language-model')
  assert.equal(app.calls[0].init.headers.authorization, 'Bearer test-user-key')
})

test('changing or clearing a key closes the old conversation and changes the route', async () => {
  const app = await page()
  await app.submit()
  app.elements['#api-key'].value = 'test-user-key'
  await app.submit()
  app.elements['#api-key'].value = ''
  await app.submit()
  assert.equal(app.agents.length, 3)
  assert.equal(app.agents[0].closed, true)
  assert.equal(app.agents[1].closed, true)
  assert.equal(app.agents[2].closed, false)
  assert.equal(app.calls[1].url, 'https://ai-gateway.vercel.sh/v4/ai/language-model')
  assert.equal(app.calls[2].url, '/api/gateway?path=%2Fv4%2Fai%2Flanguage-model')
})

test('a rejected personal key never falls back to the free proxy', async () => {
  const app = await page({ key: 'invalid-key', fail: true })
  await app.submit()
  assert.equal(app.calls.length, 1)
  assert.equal(app.calls[0].url, 'https://ai-gateway.vercel.sh/v4/ai/language-model')
  assert.equal(app.elements['#status'].textContent, 'Invalid key')
  assertIdle(app)
})

test('the key field is locked during the request and restored afterward', async () => {
  const app = await page({ key: 'test-user-key', duringFetch(elements) {
    assert.equal(elements['#api-key'].disabled, true)
    assert.equal(elements['#send'].disabled, true)
    assert.equal(elements['#stop'].disabled, false)
  } })
  await app.submit()
  assert.equal(app.elements['#api-key'].disabled, false)
  assert.equal(app.elements['#reply'].value, 'hello')
})

test('a refused request is not reported as a successful reply', async () => {
  const app = await page({ key: 'test-user-key', stopReason: 'refused' })
  await app.submit()
  assert.equal(app.elements['#status'].textContent, 'Request failed. See the reply for details.')
})

test('a browser transport failure explains what the visitor can try', async () => {
  const app = await page({ key: 'test-user-key', fail: 'HostStreamFailed' })
  await app.submit()
  assert.equal(app.elements['#status'].textContent, 'Unable to connect to AI Gateway. Check your key and connection.')
})

test('the page has a Stop button that starts disabled, and the script enables only Send', async () => {
  assert.match(html, /<button id="send" disabled>Send<\/button>/)
  assert.match(html, /<button id="stop" type="button" disabled>Stop<\/button>/)
  assertIdle(await page())
})

test('Stop ends the turn and keeps the partial reply', async () => {
  const app = await page({ hold: true })
  const done = app.submit()
  await app.held
  assert.equal(app.elements['#reply'].value, 'hello')
  app.stop()
  await done
  assert.equal(app.prompts[0].signal.aborted, true)
  assert.equal(app.elements['#status'].textContent, 'Stopped.')
  assert.equal(app.elements['#reply'].value, 'hello')
  assertIdle(app)
})

test('Stop while the agent starts cancels the prompt before it runs', async () => {
  const app = await page()
  const done = app.submit()
  app.stop()
  await done
  assert.equal(app.prompts[0].signal.aborted, true)
  assert.equal(app.calls.length, 0)
  assert.equal(app.elements['#status'].textContent, 'Stopped.')
  assert.equal(app.elements['#reply'].value, '')
  assertIdle(app)
})

test('a second Stop click before the page updates changes nothing', async () => {
  const app = await page({ hold: true })
  const done = app.submit()
  await app.held
  app.stop()
  app.stop()
  await done
  assert.equal(app.elements['#status'].textContent, 'Stopped.')
  assertIdle(app)
})

test('a prompt after Stop keeps the conversation and completes', async () => {
  const app = await page({ hold: true })
  let done = app.submit()
  await app.held
  app.stop()
  await done
  app.control.hold = false
  done = app.submit()
  await done
  assert.equal(app.agents.length, 1)
  assert.equal(app.agents[0].closed, false)
  const [first, second] = app.prompts
  assert.notEqual(second.signal, first.signal)
  assert.equal(second.signal.aborted, false)
  assert.equal(app.elements['#status'].textContent, 'Reply complete.')
  assert.equal(app.elements['#reply'].value, 'hello')
  assertIdle(app)
})

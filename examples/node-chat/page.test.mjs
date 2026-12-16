import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'
import { createContext, SourceTextModule, SyntheticModule } from 'node:vm'
import { readReply } from '../shared/read-reply.mjs'

const html = await readFile(new URL('./index.html', import.meta.url), 'utf8')
const script = html.match(/<script type="module">([\s\S]*?)<\/script>/)[1]

// Answers fetch like a browser: an abort rejects a pending request and errors a streaming body.
function chatServer() {
  const requests = []
  async function fetch(url, init) {
    const request = { url, init, prompt: JSON.parse(init.body).prompt }
    requests.push(request)
    return new Promise((resolve, reject) => {
      const { signal } = init
      if (signal.aborted) return reject(signal.reason)
      signal.addEventListener('abort', () => reject(signal.reason), { once: true })
      request.fail = (error) => reject(error)
      request.respond = (status = 200) => {
        let body
        const stream = new ReadableStream({ start(controller) { body = controller } })
        signal.addEventListener('abort', () => body.error(signal.reason), { once: true })
        resolve(new Response(stream, { status }))
        return {
          write: (text) => body.enqueue(new TextEncoder().encode(text)),
          end: () => body.close(),
        }
      }
    })
  }
  return { requests, fetch }
}

async function page() {
  const server = chatServer()
  const waiters = []
  function changed() {
    for (const waiter of waiters.splice(0)) {
      if (waiter.ready()) waiter.resolve()
      else waiters.push(waiter)
    }
  }
  // Each fake element reports its changes, so tests wait for the page instead of a timer.
  function element() {
    const listeners = {}
    const state = { value: '', textContent: '', disabled: false }
    return new Proxy(state, {
      get: (target, key) => key === 'addEventListener'
        ? (name, listener) => { listeners[name] = listener }
        : key === 'listeners' ? listeners : target[key],
      set(target, key, value) {
        target[key] = value
        changed()
        return true
      },
    })
  }
  const elements = Object.fromEntries(['form', '#send', '#stop', '#reply', '#status'].map((name) => [name, element()]))
  elements['#send'].disabled = true
  elements['#stop'].disabled = true
  const context = createContext({
    fetch: server.fetch,
    AbortController,
    document: { querySelector: (name) => elements[name] },
    FormData: class { get() { return 'Hello' } },
  })
  const replyReader = new SyntheticModule(['readReply'], function () {
    this.setExport('readReply', readReply)
  }, { context })
  const module = new SourceTextModule(script, { context })
  await module.link(() => replyReader)
  await module.evaluate()

  const send = elements['#send']
  const stop = elements['#stop']
  return {
    server,
    send,
    stop,
    get status() { return elements['#status'].textContent },
    get reply() { return elements['#reply'].value },
    submit() {
      assert.equal(send.disabled, false, 'Send is disabled')
      return elements.form.listeners.submit({ preventDefault() {} })
    },
    clickStop() {
      assert.equal(stop.disabled, false, 'Stop is disabled')
      stop.listeners.click()
    },
    until(ready) {
      if (ready()) return Promise.resolve()
      return new Promise((resolve) => waiters.push({ ready, resolve }))
    },
  }
}

function assertIdle(app) {
  assert.equal(app.send.disabled, false)
  assert.equal(app.stop.disabled, true)
}

test('the page has a Stop button that starts disabled, and the script enables only Send', async () => {
  assert.match(html, /<button id="send" disabled>Send<\/button>/)
  assert.match(html, /<button id="stop" type="button" disabled>Stop<\/button>/)
  assertIdle(await page())
})

test('Stop during the stream keeps the partial reply and ends the request', async () => {
  const app = await page()
  const done = app.submit()
  assert.equal(app.status, 'Replying…')
  assert.equal(app.send.disabled, true)
  assert.equal(app.stop.disabled, false)
  const reply = app.server.requests[0].respond()
  reply.write('A closure ')
  await app.until(() => app.reply === 'A closure ')
  app.clickStop()
  await done
  assert.equal(app.server.requests[0].init.signal.aborted, true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, 'A closure ')
  assertIdle(app)
})

test('Stop before the first byte ends the request', async () => {
  const app = await page()
  const done = app.submit()
  app.clickStop()
  await done
  assert.equal(app.server.requests[0].init.signal.aborted, true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, '')
  assertIdle(app)
})

test('a second Stop click before the page updates changes nothing', async () => {
  const app = await page()
  const done = app.submit()
  app.server.requests[0].respond().write('Partial')
  await app.until(() => app.reply === 'Partial')
  app.stop.listeners.click()
  app.stop.listeners.click()
  await done
  app.stop.listeners.click()
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, 'Partial')
  assertIdle(app)
})

test('failures that are not a Stop keep their own message', async () => {
  const app = await page()
  let done = app.submit()
  const error = app.server.requests[0].respond(500)
  error.write('The demo could not respond. Try again shortly.')
  error.end()
  await done
  assert.equal(app.status, 'The demo could not respond. Try again shortly.')
  assertIdle(app)

  done = app.submit()
  app.server.requests[1].respond(429).end()
  await done
  assert.equal(app.status, 'Request limit reached. Try again later.')
  assertIdle(app)

  done = app.submit()
  app.server.requests[2].fail(new TypeError('Failed to fetch'))
  await done
  assert.equal(app.status, 'Failed to fetch')
  assertIdle(app)
})

test('a prompt after Stop uses a new request and completes', async () => {
  const app = await page()
  let done = app.submit()
  app.clickStop()
  await done
  done = app.submit()
  const [first, second] = app.server.requests
  assert.notEqual(second.init.signal, first.init.signal)
  assert.equal(second.init.signal.aborted, false)
  const reply = second.respond()
  reply.write('Fresh reply')
  reply.end()
  await done
  assert.equal(app.status, 'Reply complete.')
  assert.equal(app.reply, 'Fresh reply')
  assertIdle(app)
})

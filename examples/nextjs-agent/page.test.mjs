import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'
import { createContext, SourceTextModule, SyntheticModule } from 'node:vm'
import swc from 'next/dist/build/swc/index.js'
import { readReply } from '../shared/read-reply.mjs'

await swc.loadBindings()
const { code } = await swc.transform(await readFile(new URL('./app/page.js', import.meta.url), 'utf8'), {
  jsc: { parser: { syntax: 'ecmascript', jsx: true }, target: 'es2022', transform: { react: { runtime: 'automatic' } } },
  module: { type: 'es6' },
})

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

function find(node, matches) {
  if (!node || typeof node !== 'object') return undefined
  if (matches(node)) return node
  for (const child of [node.props?.children].flat()) {
    const found = find(child, matches)
    if (found) return found
  }
  return undefined
}

// Renders Page with just enough of React's hooks to read the tree and press its buttons.
async function page() {
  const server = chatServer()
  const slots = []
  const effects = []
  const waiters = []
  let tree
  let slot = 0
  let Page
  function draw() {
    slot = 0
    tree = Page()
    for (const waiter of waiters.splice(0)) {
      if (waiter.ready()) waiter.resolve()
      else waiters.push(waiter)
    }
  }
  const react = {
    useState(initial) {
      const index = slot++
      if (!(index in slots)) slots[index] = initial
      return [slots[index], (next) => {
        slots[index] = typeof next === 'function' ? next(slots[index]) : next
        draw()
      }]
    },
    useRef(initial) {
      const index = slot++
      if (!(index in slots)) slots[index] = { current: initial }
      return slots[index]
    },
    useEffect(effect) {
      const index = slot++
      if (!(index in slots)) {
        slots[index] = true
        effects.push(effect)
      }
    },
  }
  const context = createContext({
    fetch: server.fetch,
    AbortController,
    FormData: class { get() { return 'Hello' } },
  })
  const modules = {
    react: new SyntheticModule(Object.keys(react), function () {
      for (const [name, value] of Object.entries(react)) this.setExport(name, value)
    }, { context }),
    'react/jsx-runtime': new SyntheticModule(['jsx', 'jsxs'], function () {
      const element = (type, props) => ({ type, props })
      this.setExport('jsx', element)
      this.setExport('jsxs', element)
    }, { context }),
    '../../shared/read-reply.mjs': new SyntheticModule(['readReply'], function () {
      this.setExport('readReply', readReply)
    }, { context }),
  }
  const module = new SourceTextModule(code, { context })
  await module.link((name) => modules[name])
  await module.evaluate()
  Page = module.namespace.default
  draw()

  const button = (label) => find(tree, (node) => node.type === 'button' && node.props.children === label)
  return {
    server,
    button,
    get status() { return find(tree, (node) => node.props?.role === 'status').props.children },
    get reply() { return find(tree, (node) => node.props?.id === 'reply').props.value },
    mount() {
      for (const effect of effects.splice(0)) effect()
    },
    submit() {
      assert.equal(button('Send').props.disabled, false, 'Send is disabled')
      const form = find(tree, (node) => node.type === 'form')
      return form.props.onSubmit({ preventDefault() {}, currentTarget: form })
    },
    stop() {
      assert.equal(button('Stop').props.disabled, false, 'Stop is disabled')
      button('Stop').props.onClick()
    },
    until(ready) {
      if (ready()) return Promise.resolve()
      return new Promise((resolve) => waiters.push({ ready, resolve }))
    },
  }
}

function assertIdle(app) {
  assert.equal(app.button('Send').props.disabled, false)
  assert.equal(app.button('Stop').props.disabled, true)
}

test('the server render shows Stop disabled, and mounting enables only Send', async () => {
  const app = await page()
  const stop = app.button('Stop')
  assert.equal(stop.props.type, 'button', 'Stop must not submit the form')
  assert.equal(stop.props.disabled, true)
  assert.equal(app.button('Send').props.disabled, true)
  app.mount()
  assertIdle(app)
})

test('Stop during the stream keeps the partial reply and ends the request', async () => {
  const app = await page()
  app.mount()
  const done = app.submit()
  assert.equal(app.status, 'Replying…')
  assert.equal(app.button('Send').props.disabled, true)
  assert.equal(app.button('Stop').props.disabled, false)
  const reply = app.server.requests[0].respond()
  reply.write('Server components ')
  await app.until(() => app.reply === 'Server components ')
  app.stop()
  await done
  assert.equal(app.server.requests[0].init.signal.aborted, true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, 'Server components ')
  assertIdle(app)
})

test('Stop before the first byte ends the request', async () => {
  const app = await page()
  app.mount()
  const done = app.submit()
  app.stop()
  await done
  assert.equal(app.server.requests[0].init.signal.aborted, true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, '')
  assertIdle(app)
})

test('a second Stop click before the page updates changes nothing', async () => {
  const app = await page()
  app.mount()
  const done = app.submit()
  app.server.requests[0].respond().write('Partial')
  await app.until(() => app.reply === 'Partial')
  const { onClick } = app.button('Stop').props
  onClick()
  onClick()
  await done
  onClick()
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, 'Partial')
  assertIdle(app)
})

test('failures that are not a Stop keep their own message', async () => {
  const app = await page()
  app.mount()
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
  app.mount()
  let done = app.submit()
  app.stop()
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

import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'
import { test } from 'node:test'
import { createContext, SourceTextModule, SyntheticModule } from 'node:vm'
import * as vue from 'vue'
import { compileScript, parse } from 'vue/compiler-sfc'
import { readReply } from '../shared/read-reply.mjs'

const { descriptor } = parse(await readFile(new URL('./app/app.vue', import.meta.url), 'utf8'), { filename: 'app.vue' })
const { content: code } = compileScript(descriptor, { id: 'app', inlineTemplate: true })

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

class Element {
  constructor(tag) {
    this.tag = tag
    this.props = {}
    this.listeners = {}
    this.children = []
    this.parentNode = null
  }
  addEventListener(name, listener) { this.listeners[name] = listener }
  get textContent() { return this.children.map((child) => child.text ?? child.textContent ?? '').join('') }
}

function find(node, matches) {
  if (matches(node)) return node
  for (const child of node.children ?? []) {
    const found = find(child, matches)
    if (found) return found
  }
  return undefined
}

// Mounts the page on a small fake DOM so the test can read it and press its buttons.
async function page() {
  const server = chatServer()
  const waiters = []
  function changed() {
    queueMicrotask(() => {
      for (const waiter of waiters.splice(0)) {
        if (waiter.ready()) waiter.resolve()
        else waiters.push(waiter)
      }
    })
  }
  function detach(node) {
    const siblings = node.parentNode?.children
    if (siblings) siblings.splice(siblings.indexOf(node), 1)
    node.parentNode = null
  }
  const renderer = vue.createRenderer({
    createElement: (tag) => new Element(tag),
    createText: (text) => ({ text, parentNode: null }),
    createComment: () => ({ text: '', parentNode: null }),
    setText(node, text) { node.text = text; changed() },
    setElementText(element, text) {
      element.children = [{ text, parentNode: element }]
      changed()
    },
    insert(child, parent, anchor) {
      detach(child)
      const index = anchor ? parent.children.indexOf(anchor) : -1
      parent.children.splice(index < 0 ? parent.children.length : index, 0, child)
      child.parentNode = parent
      changed()
    },
    remove(child) { detach(child); changed() },
    parentNode: (node) => node.parentNode,
    nextSibling(node) {
      const siblings = node.parentNode?.children ?? []
      return siblings[siblings.indexOf(node) + 1] ?? null
    },
    patchProp(element, key, previous, next) {
      if (/^on[A-Z]/.test(key)) element.listeners[key.slice(2).toLowerCase()] = next
      else element.props[key] = next
      changed()
    },
  })
  // Nuxt auto-imports these into app.vue.
  const context = createContext({
    fetch: server.fetch,
    AbortController,
    ref: vue.ref,
    onMounted: vue.onMounted,
    useHead() {},
  })
  const modules = {
    vue: new SyntheticModule(Object.keys(vue), function () {
      for (const [name, value] of Object.entries(vue)) this.setExport(name, value)
    }, { context }),
    '../../shared/read-reply.mjs': new SyntheticModule(['readReply'], function () {
      this.setExport('readReply', readReply)
    }, { context }),
  }
  const module = new SourceTextModule(code, { context })
  await module.link((name) => modules[name])
  await module.evaluate()
  const root = new Element('div')
  const mounted = renderer.createApp(module.namespace.default)

  const button = (label) => find(root, (node) => node.tag === 'button' && node.textContent === label)
  const app = {
    server,
    button,
    get status() { return find(root, (node) => node.props?.role === 'status').textContent },
    get reply() { return find(root, (node) => node.props?.id === 'reply').props.value },
    mount() { mounted.mount(root) },
    submit() {
      assert.equal(button('Send').props.disabled, false, 'Send is disabled')
      return find(root, (node) => node.tag === 'form').listeners.submit({ preventDefault() {} })
    },
    stop() {
      assert.equal(button('Stop').props.disabled, false, 'Stop is disabled')
      button('Stop').listeners.click()
    },
    until(ready) {
      if (ready()) return Promise.resolve()
      return new Promise((resolve) => waiters.push({ ready, resolve }))
    },
  }
  return app
}

async function mounted() {
  const app = await page()
  app.mount()
  await app.until(() => app.button('Send').props.disabled === false)
  return app
}

function assertIdle(app) {
  assert.equal(app.button('Send').props.disabled, false)
  assert.equal(app.button('Stop').props.disabled, true)
}

test('the first render shows Stop disabled, and mounting enables only Send', async () => {
  const app = await page()
  app.mount()
  const stop = app.button('Stop')
  assert.ok(stop, 'the page has a Stop button')
  assert.equal(stop.props.type, 'button', 'Stop must not submit the form')
  assert.equal(stop.props.disabled, true)
  assert.equal(app.button('Send').props.disabled, true)
  await app.until(() => app.button('Send').props.disabled === false)
  assertIdle(app)
})

test('Stop during the stream keeps the partial reply and ends the request', async () => {
  const app = await mounted()
  const done = app.submit()
  await app.until(() => app.button('Stop').props.disabled === false)
  assert.equal(app.status, 'Replying…')
  assert.equal(app.button('Send').props.disabled, true)
  const reply = app.server.requests[0].respond()
  reply.write('Vue tracks ')
  await app.until(() => app.reply === 'Vue tracks ')
  app.stop()
  await done
  await app.until(() => app.button('Stop').props.disabled === true)
  assert.equal(app.server.requests[0].init.signal.aborted, true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, 'Vue tracks ')
  assertIdle(app)
})

test('Stop before the first byte ends the request', async () => {
  const app = await mounted()
  const done = app.submit()
  await app.until(() => app.button('Stop').props.disabled === false)
  app.stop()
  await done
  await app.until(() => app.button('Stop').props.disabled === true)
  assert.equal(app.server.requests[0].init.signal.aborted, true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, '')
  assertIdle(app)
})

test('a second Stop click before the page updates changes nothing', async () => {
  const app = await mounted()
  const done = app.submit()
  app.server.requests[0].respond().write('Partial')
  await app.until(() => app.reply === 'Partial')
  const { click } = app.button('Stop').listeners
  click()
  click()
  await done
  click()
  await app.until(() => app.button('Stop').props.disabled === true)
  assert.equal(app.status, 'Stopped.')
  assert.equal(app.reply, 'Partial')
  assertIdle(app)
})

test('failures that are not a Stop keep their own message', async () => {
  const app = await mounted()
  let done = app.submit()
  const error = app.server.requests[0].respond(500)
  error.write('The demo could not respond. Try again shortly.')
  error.end()
  await done
  await app.until(() => app.status === 'The demo could not respond. Try again shortly.')
  await app.until(() => app.button('Send').props.disabled === false)
  assertIdle(app)

  done = app.submit()
  app.server.requests[1].respond(429).end()
  await done
  await app.until(() => app.status === 'Request limit reached. Try again later.')
  await app.until(() => app.button('Send').props.disabled === false)
  assertIdle(app)

  done = app.submit()
  app.server.requests[2].fail(new TypeError('Failed to fetch'))
  await done
  await app.until(() => app.status === 'Failed to fetch')
  await app.until(() => app.button('Send').props.disabled === false)
  assertIdle(app)
})

test('a prompt after Stop uses a new request and completes', async () => {
  const app = await mounted()
  let done = app.submit()
  await app.until(() => app.button('Stop').props.disabled === false)
  app.stop()
  await done
  await app.until(() => app.button('Send').props.disabled === false)
  done = app.submit()
  const [first, second] = app.server.requests
  assert.notEqual(second.init.signal, first.init.signal)
  assert.equal(second.init.signal.aborted, false)
  assert.equal(second.prompt, 'Explain Vue reactivity in two sentences.')
  const reply = second.respond()
  reply.write('Fresh reply')
  reply.end()
  await done
  await app.until(() => app.status === 'Reply complete.')
  assert.equal(app.reply, 'Fresh reply')
  await app.until(() => app.button('Send').props.disabled === false)
  assertIdle(app)
})

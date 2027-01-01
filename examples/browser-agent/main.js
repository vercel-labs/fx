import { createFxEngine, supportsJspi } from 'libfx/browser'
import { model } from '../shared/model.mjs'

const form = document.querySelector('form')
const send = document.querySelector('#send')
const stop = document.querySelector('#stop')
const reply = document.querySelector('#reply')
const status = document.querySelector('#status')
const keyInput = document.querySelector('#api-key')
let agent
let activeKey
let request

if (!supportsJspi()) {
  status.textContent = 'This browser does not support WebAssembly JSPI. Try desktop Chrome or Edge.'
  send.disabled = true
}

form.addEventListener('submit', async (event) => {
  event.preventDefault()
  const apiKey = keyInput.value.trim()
  const controller = new AbortController()
  request = controller
  send.disabled = true
  stop.disabled = false
  keyInput.disabled = true
  reply.value = ''
  status.textContent = 'Replying…'
  try {
    if (apiKey !== activeKey) {
      await agent?.close()
      agent = undefined
    }
    agent ??= await createFxEngine({
      apiKey: apiKey || 'demo', model,
      fetch(url, init) {
        if (apiKey) return fetch(url, init)
        const path = new URL(url).pathname
        return fetch(`/api/gateway?path=${encodeURIComponent(path)}`, init)
      },
    })
    activeKey = apiKey
    // Aborting the signal cancels the turn; the agent keeps the conversation.
    const turn = agent.prompt(new FormData(form).get('prompt'), { signal: controller.signal })
    for await (const event of turn) {
      if (event.type === 'text_delta') reply.value += event.delta
    }
    const { stopReason } = await turn.result
    status.textContent = stopReason === 'cancelled' ? 'Stopped.'
      : stopReason === 'refused' ? 'Request failed. See the reply for details.'
        : 'Reply complete.'
  } catch (error) {
    status.textContent = error.message === 'HostStreamFailed'
      ? 'Unable to connect to AI Gateway. Check your key and connection.'
      : error.message
  } finally {
    request = undefined
    send.disabled = false
    stop.disabled = true
    keyInput.disabled = false
  }
})

stop.addEventListener('click', () => request?.abort())
window.addEventListener('pagehide', () => { void agent?.close() })
send.disabled = !supportsJspi()

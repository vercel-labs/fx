'use client'

import { useEffect, useRef, useState } from 'react'
import { readReply } from '../../shared/read-reply.mjs'

export default function Page() {
  const [reply, setReply] = useState('')
  const [status, setStatus] = useState('')
  const [busy, setBusy] = useState(false)
  const [ready, setReady] = useState(false)
  const request = useRef(null)
  useEffect(() => setReady(true), [])

  async function send(event) {
    event.preventDefault()
    const prompt = new FormData(event.currentTarget).get('prompt')
    // Aborting the fetch ends the route's request.signal, which cancels the agent's turn.
    const controller = new AbortController()
    request.current = controller
    setBusy(true)
    setReply('')
    setStatus('Replying…')
    try {
      const response = await fetch('/api/chat', {
        method: 'POST', headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ prompt }),
        signal: controller.signal,
      })
      if (!response.ok) throw new Error(response.status === 429 ? 'Request limit reached. Try again later.' : await response.text())
      for await (const text of readReply(response)) setReply((previous) => previous + text)
      setStatus('Reply complete.')
    } catch (error) {
      setStatus(controller.signal.aborted ? 'Stopped.' : error.message)
    } finally {
      request.current = null
      setBusy(false)
    }
  }

  return <main>
    <h1>Next.js agent</h1>
    <p>A native libfx agent in an App Router route. Each request starts a new conversation.</p>
    <form onSubmit={send}>
      <label htmlFor="prompt">Prompt</label><br />
      <textarea id="prompt" name="prompt" rows={3} cols={30} required maxLength={2000} defaultValue="Explain server components in two sentences." /><br />
      <button disabled={!ready || busy}>Send</button>{' '}
      <button type="button" disabled={!busy} onClick={() => request.current?.abort()}>Stop</button>
    </form>
    <p role="status">{status}</p>
    <label htmlFor="reply">Reply</label><br />
    <textarea id="reply" rows={12} cols={30} readOnly value={reply} />
    <p><a href="https://github.com/vercel-labs/fx/blob/87eea42e5e9c52e2ee40abeb6656d9f346fbbfb4/examples/README.md#run-an-example">Code and setup</a></p>
  </main>
}

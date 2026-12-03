import { renameSync, writeFileSync } from "node:fs"
import { Plugin } from "@opencode/plugin/tui"

export default Plugin.define({
  id: "emacs.session",
  setup(context) {
    const file = process.env.EMACS_OPENCODE_STATE
    if (!file) return

    // The user can change sessions inside the TUI, independently of Emacs.
    // Publish the route, not a guess based on the window title or contents.
    let previous = ""
    let running: Set<string> | undefined
    let snapshotVersion = 0
    const pending = new Map<string, boolean>()
    const publish = () => {
      const route = context.ui.router.current()
      const id = route.type === "session" ? route.sessionID : null
      const session = id ? context.data.session.get(id) : undefined
      const status = id ? context.data.session.status(id)?.type : undefined
      const selected = context.ui.model.current()
      const model = selected ?? session?.model
      const busy = status === "busy" || status === "retry"
      const working = id ? pending.get(id) ?? running?.has(id) : undefined
      const state = JSON.stringify({ id, title: session?.title, model, busy, running: working })
      if (state === previous) return
      try {
        writeFileSync(`${file}.tmp`, state, { mode: 0o600 })
        renameSync(`${file}.tmp`, file)
        previous = state
      } catch {
        // Emacs may have cleaned up the terminal while OpenCode exits.
      }
    }
    const update = (sessionID: string, active: boolean) => {
      if (!running) pending.set(sessionID, active)
      else if (active) running.add(sessionID)
      else running.delete(sessionID)
    }
    const track = (sessionID: string, active: boolean) => {
      update(sessionID, active)
      publish()
    }

    // Events are live-only. Seed the state once and resync after a reconnect.
    // Preserve lifecycle changes that arrive while the snapshot is in flight.
    const sync = async () => {
      const version = ++snapshotVersion
      running = undefined
      pending.clear()
      publish()
      try {
        const response = await context.client.session.active()
        if (version !== snapshotVersion) return
        // The in-process client can return the data directly.
        running = new Set(Object.keys(response.data ?? response))
        for (const [sessionID, active] of pending) update(sessionID, active)
        pending.clear()
        publish()
      } catch {
        // Leave unknown sessions to the TUI cache and Emacs's checks on demand.
      }
    }
    const unsubscribe = [
      context.data.on("session.execution.started", ({ data }) => track(data.sessionID, true)),
      context.data.on("session.execution.succeeded", ({ data }) => track(data.sessionID, false)),
      context.data.on("session.execution.failed", ({ data }) => track(data.sessionID, false)),
      context.data.on("session.execution.interrupted", ({ data }) => track(data.sessionID, false)),
      context.data.on("server.connected", () => { void sync() }),
    ]
    void sync()
    // Route and model changes are read locally; this timer makes no API requests.
    const timer = setInterval(publish, 200)
    return () => {
      ++snapshotVersion
      clearInterval(timer)
      for (const stop of unsubscribe) stop()
    }
  },
})

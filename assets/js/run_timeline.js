// The tape of the Run view (FAB-702.9): one lane per task, one bar per dispatch, running under a
// fixed "now" line. The tape moves by `transform`; only the bar of a working agent changes width.
// The server gives the state in `data-run` and what changes as "run" events; `Replay` runs the
// recorded history again, faster and without the idle hours. Nothing here writes anything.

const LANE = 34
const MAX_LANES = 8
const LIVE_WINDOW = 1320 // seconds of history before the now line
const REPLAY_SECONDS = 75
const GAP = 30 // what is left of an idle stretch in a replay, in seconds
const ICON = {builder: "hero-pencil", verifier: "hero-beaker", reviewer: "hero-eye"}
const WORD = {builder: "Building", verifier: "Testing", reviewer: "In review"}
const CELL = {builder: "build", verifier: "test", reviewer: "review"}

const pad = n => String(n).padStart(2, "0")
const mmss = s => {
  const total = Math.floor(Math.max(0, s))
  if (total >= 3600) return `${Math.floor(total / 3600)}h ${Math.floor((total % 3600) / 60)}m`
  return `${Math.floor(total / 60)}:${pad(total % 60)}`
}
const calm = () => matchMedia("(prefers-reduced-motion: reduce)").matches

function add(parent, className, tag = "div") {
  const node = document.createElement(tag)
  node.className = className
  parent.appendChild(node)
  return node
}

export const RunTimeline = {
  mounted() {
    this.past = new Map()
    this.live = []
    this.tasks = {}
    this.offset = 0
    this.load(JSON.parse(this.el.dataset.run))
    this.handleEvent("run", data => this.load(data))
    this.onClick = event => event.target.closest("[data-replay-toggle]") && this.toggleReplay()
    this.el.addEventListener("click", this.onClick)
    this.resize = new ResizeObserver(() => this.layout())
    this.resize.observe(this.el)
    this.q("[data-field]")?.classList.add("enter")
    setTimeout(() => this.q("[data-field]")?.classList.remove("enter"), 900)
    this.tick()
  },

  // A patch of the server wrote its own clocks and classes over the replay's.
  updated() {
    if (this.replay) this.el.classList.add("replaying")
    this.label()
    this.clocks()
    this.layout()
  },

  destroyed() {
    this.gone = true
    cancelAnimationFrame(this.raf)
    clearTimeout(this.later)
    this.resize.disconnect()
  },

  q(selector) {
    return this.el.querySelector(selector)
  },

  load(data) {
    this.skew = data.now - Date.now() / 1000
    this.offset = data.offset
    Object.assign(this.tasks, data.tasks)
    for (const item of data.items) this.past.set(item.id, item)
    this.live = data.live
    if (this.live.length) this.endReplay()
    this.layout()
    // An idle page sleeps: wake it for the work that arrived.
    if (this.live.length && !this.raf && !this.later) this.tick()
  },

  // Entries of the moment: the recorded ones and the ones in flight.
  items() {
    return this.replay ? this.replay.items : [...this.past.values(), ...this.live]
  },

  now() {
    if (this.replay) return this.replay.now
    if (this.live.length) return Date.now() / 1000 + this.skew
    return Math.max(0, ...[...this.past.values()].map(i => i.finish))
  },

  // Seconds of history in sight.
  window(now) {
    const narrow = this.q("[data-field]").clientWidth < 500 ? 0.5 : 1
    if (this.replay) return Math.max(LIVE_WINDOW, this.replay.speed * 6) * narrow
    if (this.live.length) return LIVE_WINDOW * narrow
    // Idle: as far back as the last dispatches reach, so the picture is never one lonely bar.
    const starts = [...this.past.values()].map(i => i.start).sort((a, b) => a - b).slice(-26)
    return Math.min(5400, Math.max(900, (now - starts[0]) * 1.04))
  },

  tick() {
    if (this.gone) return
    this.raf = this.later = null
    const at = performance.now()
    if (this.replay) this.advance(at)
    const busy = this.replay || this.live.length
    if (busy) {
      if (at - (this.laidOut || 0) > (this.replay ? 110 : 500)) this.layout()
      else this.move()
      if (!this.ticked || at - this.ticked > 250) {
        this.ticked = at
        this.clocks()
      }
      // Reduced motion: an idle page wakes rarely, a replay moves in steps.
      if (calm()) this.later = setTimeout(() => this.tick(), this.replay ? 700 : 5000)
      else this.raf = requestAnimationFrame(() => this.tick())
    }
  },

  clocks() {
    const now = Date.now() / 1000 + this.skew
    for (const time of document.querySelectorAll("#agents-now time[data-since]"))
      time.textContent = mmss(now - time.dataset.since)
  },

  // Everything that does not change on every frame: the lanes, their order, the bars, the hours.
  layout() {
    const field = this.q("[data-field]")
    if (!field || !field.clientWidth) return
    this.laidOut = performance.now()
    const now = this.now()
    const items = this.items()
    if (!items.length) return
    const width = field.clientWidth
    const line = width * (this.live.length || this.replay ? 0.83 : 0.9)
    const span = this.window(now)
    const scale = line / span
    const origin = this.origin ?? (this.origin = items[0].start)
    Object.assign(this, {line, scale})

    const end = i => Math.min(i.finish ?? now, now)
    const seen = items.filter(i => i.start <= now && end(i) > now - span)
    const by = new Map()
    for (const i of seen) {
      const t = by.get(i.task) || {first: i.start, last: 0, live: false}
      t.first = Math.min(t.first, i.start)
      t.last = Math.max(t.last, end(i))
      t.live ||= i.finish === null || i.finish > now
      by.set(i.task, t)
    }
    const order = [...by.keys()].sort((a, b) => by.get(a).last - by.get(b).last).slice(-MAX_LANES)
    order.sort((a, b) => by.get(a).first - by.get(b).first)
    const row = new Map(order.map((task, index) => [task, index]))

    this.names ||= new Map()
    for (const [task, held] of this.names)
      if (!row.has(task)) {
        held.name.remove()
        held.lane.remove()
        this.names.delete(task)
      }
    for (const [task, index] of row) {
      let held = this.names.get(task)
      if (!held) {
        const [code, title] = this.tasks[task]
        held = {name: add(this.q("[data-names]"), ""), lane: add(this.q("[data-lanes]"), "lane")}
        add(held.name, "", "b").textContent = code
        add(held.name, "", "span").textContent = title
        held.name.title = `${code} ${title}`
        this.names.set(task, held)
      }
      held.name.className = by.get(task).live || (!this.live.length && !this.replay) ? "" : "off"
      held.name.style.transform = held.lane.style.transform = `translateY(${index * LANE}px)`
    }

    this.bars ||= new Map()
    const keep = new Set()
    for (const i of seen) {
      if (!row.has(i.task)) continue
      keep.add(i.id)
      let held = this.bars.get(i.id)
      if (!held) {
        held = {row: add(this.q("[data-tape]"), "row-of")}
        held.bar = add(held.row, "")
        this.bars.set(i.id, held)
      }
      const live = i.finish === null || i.finish > now
      const look = `bar ${i.role}${live ? " live" : i.passed ? "" : " no"}`
      if (held.bar.className !== look) held.bar.className = look
      held.live = live ? i : null
      held.row.style.transform = `translateY(${row.get(i.task) * LANE}px)`
      held.row.style.left = `${(i.start - origin) * scale}px`
      held.row.style.width = `${Math.max(6, (end(i) - i.start) * scale - 3)}px`
    }
    for (const [id, held] of this.bars)
      if (!keep.has(id)) {
        held.row.remove()
        this.bars.delete(id)
      }

    for (const part of ["now", "after"]) this.q(`.lanes [data-${part}]`).style.left = `${line}px`
    this.ticks(width, now, span)
    this.move()
  },

  // Every frame: the tape, and the bars still growing.
  move() {
    if (!this.scale) return
    const now = this.now()
    const left = this.line - (now - this.origin) * this.scale
    this.q("[data-tape]").style.transform = `translate3d(${left}px,0,0)`
    for (const {row, live} of this.bars.values())
      if (live) row.style.width = `${Math.max(6, (now - live.start) * this.scale - 3)}px`
  },

  // The hours: how long ago while something runs, the wall clock when it is over.
  ticks(width, now, span) {
    const running = this.live.length > 0
    const step = [60, 300, 600, 900, 1800, 3600].find(s => s * this.scale >= 105) || 7200
    const clock = this.wall(now)
    const key = [width, span, step, running, !!this.replay, this.replay || !running ? clock : ""].join()
    if (key === this.ticked_key) return
    this.ticked_key = key
    const holder = this.q("[data-ticks]")
    holder.textContent = ""
    for (let ago = 0; ago < span; ago += step) {
      const x = this.line - ago * this.scale
      if (x < 34) break
      if (this.replay && ago) {
        add(holder, "tick").style.left = `${x}px`
        continue
      }
      const tick = add(holder, ago ? "tick" : "tick bare")
      tick.style.left = `${x}px`
      add(tick, "", "em").textContent =
        running && !this.replay ? (ago ? `${ago / 60} min ago` : "now") : this.wall(now - ago)
    }
  },

  wall(second) {
    const real = this.replay ? this.replay.real(second) : second
    const date = new Date((real + this.offset) * 1000)
    return `${pad(date.getUTCHours())}:${pad(date.getUTCMinutes())}`
  },

  // ---- replay ----

  toggleReplay() {
    if (this.replay) this.endReplay()
    else this.startReplay()
  },

  startReplay() {
    const items = [...this.past.values()].sort((a, b) => a.start - b.start)
    if (!items.length) return
    // Idle stretches shrink to GAP: `points` maps the real second to the played one.
    const points = [[items[0].start, 0]]
    let [real, played] = points[0]
    let end = items[0].start
    for (const i of items) {
      if (i.start > end + GAP) {
        played += end - real + GAP
        real = i.start
        points.push([real, played])
      }
      end = Math.max(end, i.finish)
    }
    const at = second => {
      const [from, to] = points.findLast(p => p[0] <= second) || points[0]
      return to + second - from
    }
    const last = items.reduce((m, i) => Math.max(m, at(i.finish)), 0)
    const speed = Math.max(20, last / REPLAY_SECONDS)
    this.replay = {
      items: items.map(i => ({...i, start: at(i.start), finish: at(i.finish)})),
      real: second => {
        const [from, to] = points.findLast(p => p[1] <= second) || points[0]
        return from + second - to
      },
      speed,
      last,
      now: 0,
      began: performance.now(),
      cells: [...this.el.querySelectorAll("#cells i")].map(node => [node, node.className]),
      texts: ["#tasks-percent", "#spend-total", "#tasks-left"].map(s => this.q(s)).map(n => [n, n.textContent]),
    }
    this.cost = items.reduce((sum, i) => sum + i.cost, 0)
    this.el.classList.add("replaying")
    this.label()
    this.slots()
    this.reset()
    cancelAnimationFrame(this.raf)
    this.tick()
  },

  advance(at) {
    const r = this.replay
    r.now = ((at - r.began) / 1000) * r.speed
    if (r.now > r.last + r.speed) return this.endReplay()
    this.q("#replay-bar").style.transform = `scaleX(${Math.min(1, r.now / r.last)})`
    if (r.drawn && at - r.drawn < 110) return
    r.drawn = at

    const past = r.items.filter(i => i.finish <= r.now)
    const live = r.items.filter(i => i.start <= r.now && i.finish > r.now).slice(0, 4)
    this.cards.forEach((card, n) => this.fill(card, live[n], r.now))
    this.grid(past, live)

    const share = past.reduce((sum, i) => sum + i.cost, 0) / (this.cost || 1)
    this.q("#spend-curve")?.style.setProperty("--play", `${(past.length / r.items.length) * 100}%`)
    const [total, text] = r.texts[1]
    total.textContent = `$${(parseFloat(text.slice(1)) * share).toFixed(2)}`
  },

  // The grid of tasks as it stood at that second.
  grid(past, live) {
    const r = this.replay
    const working = new Map(live.map(i => [i.task, i.role]))
    const last = new Map()
    for (const i of past) last.set(i.task, i)
    const left = new Set(r.items.filter(i => i.finish > r.now).map(i => i.task))
    let done = 0
    for (const [node] of r.cells) {
      const task = Number(node.dataset.task)
      const before = last.get(task)
      let look = ""
      if (working.has(task)) look = CELL[working.get(task)]
      else if (before && !left.has(task) && before.passed) look = "done"
      else if (before && !before.passed) look = "rework"
      if (look === "done") done++
      if (node.className !== look) node.className = look
    }
    r.texts[2][0].textContent = `${r.cells.length - done} to go`
    r.texts[0][0].textContent = `${Math.round((done / Math.max(1, r.cells.length)) * 100)}%`
  },

  endReplay() {
    const r = this.replay
    if (!r) return
    this.replay = null
    for (const [node, look] of [...r.cells]) node.className = look
    for (const [node, text] of r.texts) node.textContent = text
    this.q("#spend-curve")?.style.removeProperty("--play")
    this.q("#replay-bar").style.transform = ""
    this.el.classList.remove("replaying")
    this.label()
    this.reset()
    this.layout()
  },

  label() {
    const button = this.q("[data-replay-toggle]")
    if (!button) return
    button.lastElementChild.textContent = this.replay ? "Stop" : "Replay"
    button.firstElementChild.className = `size-4 ${this.replay ? "hero-stop-solid" : "hero-play-solid"}`
  },

  // The four cards of a replay.
  slots() {
    const holder = this.q("#agents-replay")
    holder.textContent = ""
    this.cards = [0, 1, 2, 3].map(() => {
      const card = add(holder, "agent idle")
      const head = add(card, "r")
      return {
        card,
        icon: add(head, "", "span"),
        word: add(head, "", "span"),
        time: add(head, "", "time"),
        title: add(card, "", "p"),
        note: add(card, "", "small"),
      }
    })
  },

  fill(slot, item, now) {
    slot.card.className = `agent ${item ? item.role : "idle"}`
    slot.icon.className = item ? `${ICON[item.role]} size-[18px]` : ""
    slot.word.textContent = item ? WORD[item.role] : "Free slot"
    slot.time.textContent = item ? mmss(now - item.start) : ""
    slot.title.textContent = item ? this.tasks[item.task][1] : "Waiting for a ready task"
    slot.note.textContent = item
      ? `${this.tasks[item.task][0]}, ${item.model || "checked by code"}`
      : " "
  },

  // Another time scale: every bar and hour is drawn again.
  reset() {
    this.ticked_key = null
    this.origin = this.replay ? 0 : undefined
    for (const {row} of this.bars?.values() || []) row.remove()
    this.bars = new Map()
  },
}

export const protocols = ['http/1.1', 'h2', 'h3']
export const labels = ['HTTP/1.1', 'HTTP/2', 'HTTP/3']
export const columns = 12
export const rows = 8
export const tiles = columns * rows

function protocolName(id) {
  return labels[protocols.indexOf(id)] || id || 'unknown'
}

// A race is always a fixed set of images from the three configured origins.
// Check both ends. A reverse proxy can terminate one protocol and use another.
export async function runRace(origins, signal, onTile, onStart) {
  const id = crypto.randomUUID()
  const timings = new Map()
  const observer = new PerformanceObserver((list) => {
    for (const entry of list.getEntries()) {
      if (entry.name.includes(id)) timings.set(entry.name, entry.nextHopProtocol)
    }
  })
  observer.observe({ type: 'resource' })
  const lanes = protocols.map(() => ({ arrivals: [] }))
  const request = async (lane, tile, tag) => {
    const url = `${origins[lane]}/tiles/${tile}.svg?run=${id}-${tag}`
    const res = await fetch(url, {
      credentials: 'omit',
      signal,
      redirect: 'error',
      cache: 'no-store',
    })
    if (!res.ok || !res.headers.get('Content-Type')?.startsWith('image/svg+xml')) {
      throw new Error('Tile unavailable')
    }
    const blob = await res.blob()
    return { url, origin: res.headers.get('X-Mojo-Protocol'), blob, at: performance.now() }
  }

  const verify = async (lane, tile) => {
    // Resource Timing records can arrive a task later, or after the default
    // 250-entry performance buffer has filled. The observer covers both.
    let browser
    for (let i = 0; i < 10 && !browser; i++) {
      browser =
        timings.get(tile.url) ||
        performance.getEntriesByName(tile.url, 'resource')[0]?.nextHopProtocol
      if (!browser) await new Promise((done) => setTimeout(done, 15))
    }
    if (browser !== protocols[lane] || tile.origin !== protocols[lane]) {
      throw new Error(`Browser ${protocolName(browser)} · Server ${protocolName(tile.origin)}`)
    }
  }
  try {
    await Promise.all(
      lanes.map(async (lane, i) => {
        // Give Alt-Svc a chance to negotiate HTTP/3. No fallback is counted.
        for (let attempt = 0; attempt < (i === 2 ? 3 : 1); attempt++) {
          try {
            if (attempt) await new Promise((done) => setTimeout(done, 350))
            await verify(i, await request(i, 0, 'probe' + attempt))
            return
          } catch (error) {
            if (signal.aborted) throw error
            if (i !== 2 || attempt === 2) lane.error = error.message
          }
        }
      }),
    )
    signal.throwIfAborted()
    onStart(lanes)
    const start = performance.now()
    // Use the same deterministic, interleaved tile order in all three lanes.
    const next = [0, 0, 0]
    async function load(i) {
      const lane = lanes[i]
      while (!lane.error && next[i] < tiles) {
        const key = (next[i]++ * 37) % tiles
        try {
          const tile = await request(i, key, 'tile')
          await verify(i, tile)
          if (lane.error || signal.aborted) return
          const ms = Math.round((tile.at - start) * 1000) / 1000
          lane.arrivals.push([key, ms])
          onTile(i, key, ms, tile.blob)
        } catch (error) {
          if (signal.aborted) throw error
          lane.error = error.message
        }
      }
    }
    // Round robin across lanes, with at most twelve outstanding requests each.
    await Promise.all(Array.from({ length: 36 }, (_, i) => load(i % 3)))
    signal.throwIfAborted()
    return lanes.map((lane) => {
      lane.arrivals.sort((a, b) => a[1] - b[1])
      return lane
    })
  } finally {
    observer.disconnect()
  }
}

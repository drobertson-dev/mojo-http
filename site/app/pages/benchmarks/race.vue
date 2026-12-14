<script setup>
import { ArrowRight, Play, Pause, Square, RotateCcw } from '@lucide/vue'
import { columns, rows, tiles, labels, runRace } from '../../utils/race'
import recorded from '../../race.json'
useSeoMeta({
  title: 'Protocol race',
  description:
    'Watch three Mojo HTTP origins deliver the same image over HTTP/1.1, HTTP/2 and HTTP/3.',
})

const origins = useRuntimeConfig().public.raceOrigins
const live = ref(false)
const busy = ref(false)
const playing = ref(false)
const duration = Math.ceil(Math.max(...recorded.lanes.map((l) => l.arrivals.at(-1)[1])))
const at = ref(duration)
const playbackRate = Math.max(1, Math.round(5000 / duration))
const readout = (ms) => ms.toFixed(1) + ' ms'
const actual = ref([])
const message = ref('')
const preview = computed(() =>
  recorded.lanes.map((lane) => {
    const endsAt = lane.arrivals.at(-1)[1]
    const arrivals = lane.arrivals.filter(([, time]) => time <= at.value)
    return {
      count: arrivals.length,
      ended: at.value >= endsAt,
      elapsed: Math.min(at.value, endsAt),
      shown: new Set(arrivals.map(([key]) => key)),
    }
  }),
)
const lanes = computed(() => (live.value ? actual.value : preview.value))
const positions = Array.from({ length: tiles }, (_, i) => ({
  backgroundPosition:
    (100 * (i % columns)) / (columns - 1) +
    '% ' +
    (100 * Math.floor(i / columns)) / (rows - 1) +
    '%',
}))
const summary = computed(() => {
  if (message.value) return message.value
  if (!lanes.value.every((l) => l.ended || l.error))
    return 'Each timer stops when the last tile body arrives.'
  const times = lanes.value.filter((l) => !l.error).map((l) => l.elapsed)
  if (times.length < 3)
    return 'One or more protocols could not be verified. There is no three-way result.'
  return (
    readout(Math.max(...times) - Math.min(...times)) +
    ' separates the first and last finish in this run.'
  )
})
let frame, controller
function pause() {
  cancelAnimationFrame(frame)
  playing.value = false
}
function scrub(e) {
  pause()
  at.value = Number(e.target.value)
}
function play() {
  if (playing.value) return pause()
  if (at.value >= duration) at.value = 0
  const start = performance.now() - at.value * playbackRate
  playing.value = true
  function tick(now) {
    at.value = Math.min(duration, Math.max(0, (now - start) / playbackRate))
    if (at.value >= duration) pause()
    else frame = requestAnimationFrame(tick)
  }
  frame = requestAnimationFrame(tick)
}
function clearTiles() {
  for (const lane of actual.value)
    for (const url of Object.values(lane.images)) URL.revokeObjectURL(url)
  actual.value = labels.map(() => ({ images: {}, count: 0, elapsed: 0 }))
}
function stop() {
  controller?.abort()
  controller = null
  busy.value = false
  message.value = 'Race stopped.'
}
function select(value) {
  if (value === live.value) return
  pause()
  stop()
  clearTiles()
  message.value = value ? 'Run the race to check all three connections.' : ''
  live.value = value
  at.value = duration
}
async function start() {
  if (busy.value) return stop()
  clearTiles()
  busy.value = true
  message.value = 'Checking the negotiated protocols…'
  const request = new AbortController()
  controller = request
  const timeout = setTimeout(() => request.abort(), 20000)
  try {
    const result = await runRace(
      origins,
      request.signal,
      (i, key, ms, blob) => {
        if (controller !== request) return
        const lane = actual.value[i]
        lane.images[key] = URL.createObjectURL(blob)
        lane.elapsed = Math.max(ms, lane.elapsed)
        lane.count++
        lane.ended = lane.count === tiles
      },
      (probes) => {
        if (controller !== request) return
        message.value = ''
        probes.forEach((lane, i) => (actual.value[i].error = lane.error))
      },
    )
    if (controller === request) result.forEach((lane, i) => (actual.value[i].error = lane.error))
  } catch {
    if (controller === request)
      message.value = request.signal.aborted
        ? 'Race timed out.'
        : 'Unable to verify these connections in this browser.'
  } finally {
    clearTimeout(timeout)
    if (controller === request) {
      busy.value = false
      controller = null
    }
  }
}
onBeforeUnmount(() => {
  pause()
  stop()
  clearTiles()
})
</script>
<template>
  <div>
    <div class="eyebrow">
      <span />{{ live ? 'Live browser test' : 'Recorded in Chromium' }}<i>/</i
      >{{ live ? 'Three origins' : recorded.date }}
    </div>
    <h1>Protocol <em>race</em></h1>
    <p class="lead">
      Three Mojo HTTP servers deliver the same picture in small tiles, each over a different
      protocol. Watch all {{ tiles * 3 }} requests arrive.
    </p>
    <section class="bench-box">
      <div class="bench-toolbar">
        <div class="switch" v-if="origins.length">
          <button :aria-pressed="!live" @click="select(false)">Recording</button>
          <button :aria-pressed="live" @click="select(true)">Live</button>
        </div>
        <div class="bench-tags">
          <span>{{
            live ? 'Browser → Mojo HTTP' : 'Loopback · ' + playbackRate + '× slower'
          }}</span>
          {{ tiles }} tiles each · HTTPS
        </div>
        <button v-if="live" class="bench-go" @click="start">
          <Square v-if="busy" :size="12" fill="currentColor" /><Play
            v-else
            :size="14"
            fill="currentColor"
          />{{ busy ? 'Stop' : 'Run race' }}
        </button>
        <button v-else class="bench-go" @click="play">
          <Pause v-if="playing" :size="14" /><RotateCcw v-else-if="at >= duration" :size="14" />
          <Play v-else :size="14" fill="currentColor" />{{
            playing ? 'Pause' : at >= duration ? 'Replay race' : 'Play'
          }}
        </button>
      </div>
      <div class="panes">
        <div class="lane" v-for="(lane, i) in lanes" :key="i">
          <div class="lane-title">
            <h2>{{ labels[i] }}</h2>
            <span>{{ i === 2 ? 'QUIC' : 'TCP' }}</span>
          </div>
          <div class="mosaic" :style="{ '--cols': columns, '--rows': rows }">
            <template v-if="!live">
              <span
                v-for="(pos, index) in positions"
                :key="index"
                :class="{ visible: lane.shown.has(index) }"
                :style="pos"
              />
            </template>
            <template v-else>
              <span v-for="index in tiles" :key="index">
                <img v-if="lane.images[index - 1]" :src="lane.images[index - 1]" alt="" />
              </span>
            </template>
            <div v-if="lane.error" class="failed">
              Unverified<span>{{ lane.error }}</span>
            </div>
          </div>
          <div class="finish">
            <strong>{{ lane.error ? '—' : readout(lane.elapsed) }}</strong
            ><span>{{ lane.count }} / {{ tiles }}</span>
          </div>
          <div class="progress"><div :style="{ width: (lane.count / tiles) * 100 + '%' }" /></div>
        </div>
      </div>
      <div class="foot">
        <input
          v-if="!live"
          type="range"
          aria-label="Recorded time"
          min="0"
          :max="duration"
          :value="at"
          :aria-valuetext="readout(at)"
          @input="scrub"
        />
        <span role="status">{{ summary }}</span>
      </div>
    </section>
    <div class="bench-more">
      <div>
        <h2>{{ live ? 'What your browser negotiated' : 'About this run' }}</h2>
        <p v-if="live">
          The browser decides which protocol to use. We check Resource Timing and the server header
          on every tile. A missing reading or a fallback disqualifies that lane.
        </p>
        <p v-else>
          Chromium {{ recorded.browser.split('.')[0] }} fetched real tiles from three local Mojo
          HTTP origins. We selected QUIC for the third origin and verified the protocol on both ends
          for every tile. The replay uses those arrival times and sends no test traffic. Framework
          build <code>{{ recorded.build }}</code
          >.
        </p>
        <NuxtLink to="/docs/source-examples-docs-race-mojo"
          >Read the Mojo server <ArrowRight :size="15"
        /></NuxtLink>
      </div>
      <div>
        <h2>Why results vary</h2>
        <p>
          Each origin gets a warm-up request, then up to 12 simultaneous tile requests with caching
          disabled. Timers stop when the last body arrives. Latency, packet loss and browser
          scheduling can change the order.
        </p>
        <NuxtLink to="/docs/architecture"
          >Try delaying one packet <ArrowRight :size="15"
        /></NuxtLink>
      </div>
    </div>
  </div>
</template>
<style scoped>
.panes {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  background: #111;
}
.lane {
  padding: 22px;
}
.lane + .lane {
  border-left: 1px solid var(--hair);
}
.lane-title,
.finish {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  color: var(--soft);
  font: 12px var(--mono);
}
.lane-title h2 {
  color: var(--ink);
  font: 500 18px var(--mono);
  letter-spacing: -0.045em;
}
.mosaic {
  margin: 17px 0;
  border-radius: 6px;
  overflow: hidden;
  aspect-ratio: 3/2;
  display: grid;
  grid-template-rows: repeat(var(--rows), 1fr);
  grid-template-columns: repeat(var(--cols), 1fr);
  position: relative;
  background: #181818;
}
.mosaic > span {
  box-shadow: inset 0 0 0 0.6px #272727;
  min-width: 0;
  min-height: 0;
}
.mosaic .visible {
  background-image: url('/race.svg');
  background-size: calc(var(--cols) * 100%) calc(var(--rows) * 100%);
  box-shadow: none;
}
.mosaic img {
  display: block;
  width: 100%;
  height: 100%;
}
.failed {
  position: absolute;
  inset: 0;
  background: #1c1916e8;
  display: grid;
  text-align: center;
  align-content: center;
  padding: 12px;
  color: var(--gold);
  font-size: 15px;
}
.failed span {
  font-size: 12px;
  color: var(--sub);
  overflow-wrap: anywhere;
}
.finish strong {
  font: 500 clamp(16px, 2vw, 23px) var(--mono);
  color: var(--gold);
  letter-spacing: -0.04em;
}
.progress {
  background: #313131;
  margin-top: 14px;
  height: 3px;
}
.progress div {
  background: var(--gold);
  height: 100%;
}
.foot {
  display: flex;
  flex-direction: column;
  gap: 15px;
  padding: 19px 22px;
  border-top: 1px solid var(--hair);
  font-size: 14px;
  color: var(--sub);
}
input {
  width: 100%;
  margin: 0;
  accent-color: var(--gold);
  cursor: pointer;
}
@media (max-width: 860px) {
  .lane {
    padding: 14px;
  }
}
@media (max-width: 690px) {
  .panes {
    grid-template-columns: minmax(0, 1fr);
  }
  .lane {
    display: grid;
    grid-template-columns: minmax(0, 0.96fr) minmax(0, 1fr);
    grid-template-rows: auto auto 4px;
    gap: 8px 16px;
    align-content: center;
  }
  .mosaic {
    grid-column: 1;
    grid-row: 1 / 4;
    margin: 0;
    align-self: center;
  }
  .lane + .lane {
    border-top: 1px solid var(--hair);
    border-left: 0;
  }
  .lane-title,
  .finish {
    grid-column: 2;
    flex-wrap: wrap;
    font-size: 11px;
    gap: 3px;
  }
  .lane-title h2 {
    font-size: 14px;
  }
  .progress {
    margin-top: 0;
    grid-column: 2;
  }
  .foot {
    padding: 14px;
  }
  .failed {
    font-size: 11px;
    padding: 4px;
  }
  .failed span {
    font-size: 10px;
  }
}
</style>

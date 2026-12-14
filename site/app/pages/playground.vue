<script setup>
import { ArrowRight, BookOpen, Check, Copy, Play, Radio, RotateCcw, Square } from '@lucide/vue'
import { cards, path } from '../generated/playground.json'
import { examples } from '../utils/playground.js'
useSeoMeta({
  title: 'Playground',
  description: 'Explore three Mojo HTTP handlers, their source code and example responses.',
})

const live = useRuntimeConfig().public.livePlayground
const route = useRoute()
const current = ref('hello')
const item = computed(() => examples[current.value])
const source = computed(() => cards.find((card) => card.id === current.value))
const running = ref(false)
const error = ref('')
const concurrent = ref(true)
const result = ref(null)
const copied = ref(false)
let controller, copyTimer

function reset() {
  controller?.abort()
  controller = null
  running.value = false
  error.value = ''
  result.value = null
  copied.value = false
}
function choose(id) {
  if (current.value === id) return
  reset()
  current.value = id
}
function fromQuery() {
  const id = route.query.example
  choose(cards.some((c) => c.id === id) ? id : 'hello')
}
onMounted(fromQuery)
watch(() => route.query.example, fromQuery)
onBeforeUnmount(() => {
  reset()
  clearTimeout(copyTimer)
})
async function copy() {
  try {
    await navigator.clipboard.writeText(source.value.code)
    copied.value = true
    clearTimeout(copyTimer)
    copyTimer = setTimeout(() => (copied.value = false), 1800)
  } catch {
    window.getSelection()?.selectAllChildren(document.querySelector('.lab pre'))
  }
}

function protocol(value) {
  if (value === 'h2') return 'HTTP/2'
  if (value?.startsWith('h3')) return 'HTTP/3'
  return value?.toUpperCase()
}
const milliseconds = (n) => n.toLocaleString('en-US', { maximumFractionDigits: 1 }) + ' ms'
function stop() {
  controller?.abort()
  controller = null
  running.value = false
  error.value = 'Request stopped.'
}
async function run() {
  if (running.value || !live) return
  const request = new AbortController()
  controller = request
  const isStream = current.value === 'ticks'
  const url = item.value.url
  const options = { signal: request.signal, cache: 'no-store' }
  error.value = ''
  result.value = { events: [], body: '', ready: false }
  const data = result.value
  running.value = true
  const timeout = setTimeout(() => request.abort(), 15000)
  const start = performance.now()
  try {
    const response = await fetch(url, options)
    const origin = response.headers.get('X-Mojo-Protocol')
    const timing = response.headers.get('Server-Timing')?.match(/\bprepare;dur=([0-9.e+-]+)/i)
    if (!response.ok || (!origin && !timing)) throw new Error('Missing live handler')
    data.status = response.status
    data.origin = origin
    data.prep =
      timing && Number.isFinite(Number(timing[1]))
        ? (Number(timing[1]) * 1000).toFixed(2) + ' µs'
        : null
    data.type = response.headers.get('content-type')?.split(';')[0]
    let second
    if (isStream) {
      const reader = response.body.pipeThrough(new TextDecoderStream()).getReader()
      let buffer = ''
      while (true) {
        const part = await reader.read()
        if (part.done) break
        buffer += part.value
        const lines = buffer.split('\n')
        buffer = lines.pop()
        const arrival = performance.now() - start
        if (lines.length > 1) data.buffered = true
        for (const line of lines) {
          data.events.push({ line, time: arrival })
          if (data.events.length === 1 && concurrent.value) {
            second = fetch(examples.hello.url, options)
              .then(async (r) => {
                if (!r.ok || !(r.headers.has('X-Mojo-Protocol') || r.headers.has('Server-Timing')))
                  throw new Error('Greeting unavailable')
                const line = await r.text()
                data.events.push({ line, time: performance.now() - start, greeting: true })
              })
              .catch(() => {
                data.greetingFailed = true
              })
          }
        }
      }
      if (buffer || data.events.filter((e) => !e.greeting).length !== 5)
        throw new Error('Incomplete stream')
    } else data.body = await response.text()
    // Keep the main request's time independent of any overlapping greeting.
    data.total = milliseconds(performance.now() - start)
    const entry = performance.getEntriesByName(response.url, 'resource').at(-1)
    data.browser = protocol(entry?.nextHopProtocol)
    if (second) await second
    data.ready = true
  } catch {
    if (controller === request) {
      error.value = request.signal.aborted
        ? 'The request timed out. Try again.'
        : 'The live example could not finish. Try again or open the source.'
      request.abort()
    }
  } finally {
    clearTimeout(timeout)
    if (controller === request) {
      running.value = false
      controller = null
    }
  }
}
</script>
<template>
  <article class="lab report">
    <div class="eyebrow"><span />Mojo HTTP <i>/</i> Playground</div>
    <h1>{{ live ? 'Run' : 'Explore' }} a <em>request</em></h1>
    <p class="lead">
      {{
        live
          ? 'Call a precompiled Mojo handler and see what reaches your browser.'
          : 'Explore the handlers and their sample responses. Live requests need the Mojo HTTP preview server.'
      }}
    </p>
    <nav class="examples" aria-label="Examples">
      <NuxtLink
        v-for="c in cards"
        :key="c.id"
        :to="{ path: '/playground', query: { example: c.id } }"
        :aria-current="current === c.id ? 'page' : undefined"
        >{{ examples[c.id].title }}</NuxtLink
      >
    </nav>
    <div class="columns">
      <div class="snippet">
        <div class="bar">
          <NuxtLink :to="path"
            ><img src="/mark.svg" width="16" height="15" alt="" />docs_playground.mojo</NuxtLink
          >
          <button @click="copy" aria-label="Copy handler">
            <Check v-if="copied" :size="16" /><Copy v-else :size="16" />
          </button>
        </div>
        <pre><code v-html="source.html"/></pre>
      </div>
      <section class="exchange">
        <div class="request">
          <code><b>GET</b> {{ item.url }}</code>
          <button v-if="live" class="run" @click="running ? stop() : run()">
            <Square v-if="running" :size="13" fill="currentColor" />
            <RotateCcw v-else-if="result?.ready" :size="14" />
            <Play v-else :size="13" fill="currentColor" />
            {{ running ? 'Stop' : result?.ready ? 'Run again' : 'Run' }}
          </button>
          <span v-else class="badge">Sample</span>
        </div>
        <label v-if="current === 'ticks' && live" class="overlap">
          <input type="checkbox" v-model="concurrent" :disabled="running" @change="reset" /> Send a
          greeting request after tick 0
        </label>
        <div class="response">
          <div class="topline">
            <h2>{{ live ? 'Response' : 'Example response' }}</h2>
            <span v-if="result?.status && !error">{{ result.status }} · {{ result.type }}</span>
          </div>
          <p v-if="error" role="alert">{{ error }}</p>
          <p v-else-if="live && !result" class="empty">
            <Radio :size="23" />Run the example to see the response and timings.
          </p>
          <pre v-else-if="!live">{{ item.sample }}</pre>
          <ol v-else-if="current === 'ticks' && result.events.length" class="events">
            <li v-for="(e, i) in result.events" :key="i" :class="{ greeting: e.greeting }">
              <time>{{ milliseconds(e.time) }}</time
              ><code>{{ e.line }}</code
              ><small v-if="e.greeting" :title="'GET ' + examples.hello.url">Greeting</small>
            </li>
          </ol>
          <pre v-else>{{ result.body || 'Waiting for response…' }}</pre>
          <p v-if="result?.greetingFailed && !error" role="status">The second request failed.</p>
          <p v-if="result?.buffered && !error">
            Several lines arrived together. A proxy or the browser may have buffered the response.
          </p>
          <span class="status" role="status">{{
            running
              ? 'Request in progress'
              : result?.ready
                ? 'Response received in ' + result.total
                : ''
          }}</span>
        </div>
        <dl v-if="live && result?.status && !error">
          <div>
            <dt>Server prep</dt>
            <dd>{{ result.prep || 'Unavailable' }}</dd>
          </div>
          <div>
            <dt>Browser total</dt>
            <dd>{{ result.total || 'Receiving…' }}</dd>
          </div>
          <div>
            <dt>At Mojo HTTP</dt>
            <dd>{{ result.origin || 'Unavailable' }}</dd>
          </div>
          <div v-if="result.browser && result.origin !== result.browser">
            <dt>At browser</dt>
            <dd>{{ result.browser }}</dd>
          </div>
        </dl>
      </section>
    </div>
    <div class="notes">
      <div>
        <h2>{{ item.label }}</h2>
        <p>{{ item.description }}</p>
        <NuxtLink :to="item.docs[1]"><BookOpen :size="15" />{{ item.docs[0] }}</NuxtLink>
      </div>
      <div v-if="live">
        <h2>Reading the timings</h2>
        <p>
          Server prep measures the handler up to
          {{ current === 'ticks' ? 'the first send' : 'the buffered response' }}. Browser total
          includes the network and the full body. A proxy can use a different protocol on each side.
        </p>
        <NuxtLink to="/benchmarks/replay">Replay a load test <ArrowRight :size="14" /></NuxtLink>
      </div>
      <div v-else>
        <h2>Run locally</h2>
        <p>
          Build the docs with live examples enabled, then start the single-worker preview server.
        </p>
        <NuxtLink to="/docs/static-sites#run-the-playground"
          >Local setup <ArrowRight :size="14"
        /></NuxtLink>
      </div>
    </div>
  </article>
</template>

<style scoped>
.lab {
  max-width: 1240px;
}
.examples {
  display: flex;
  gap: 28px;
  align-items: center;
  border-bottom: 1px solid var(--hair);
  margin: 26px 0;
  color: var(--sub);
  font-size: 14px;
}
.examples a {
  padding: 10px 0;
  border-bottom: 2px solid transparent;
}
.examples a[aria-current] {
  color: var(--gold);
  border-color: currentColor;
}
.columns,
.notes {
  display: grid;
  grid-template-columns: minmax(0, 1.15fr) minmax(0, 1fr);
  gap: 22px;
}
.snippet {
  margin: 0;
  align-self: start;
}
.snippet pre {
  min-height: 224px;
}
.exchange {
  border: 1px solid #383838;
  border-radius: 11px;
  overflow: hidden;
  background: #131313;
  min-width: 0;
  display: flex;
  flex-direction: column;
}
.request,
.run,
.overlap,
.topline,
.notes a,
.events li,
.empty {
  display: flex;
  align-items: center;
  gap: 10px;
}
.request,
.topline {
  justify-content: space-between;
  flex-wrap: wrap;
}
.request {
  min-height: 67px;
  padding: 14px 18px;
  background: #1b1b1b;
  border-bottom: 1px solid #373737;
}
.request code {
  font-size: 13px;
  overflow-wrap: anywhere;
}
.request b,
.badge,
.topline span,
.notes a {
  color: var(--gold);
}
.run {
  font-size: 13px;
  font-weight: 580;
  border-radius: 6px;
  padding: 7px 14px;
  background: var(--gold);
  color: #191407;
  gap: 7px;
}
.run:hover {
  background: #f6dca3;
}
.overlap {
  font-size: 13px;
  padding: 11px 18px;
  color: var(--sub);
  border-bottom: 1px solid var(--hair);
}
.overlap input {
  accent-color: var(--gold);
  width: 15px;
  height: 15px;
}
.response {
  flex: 1;
  display: flex;
  flex-direction: column;
  padding: 18px;
}
h2 {
  font-size: 16px;
  letter-spacing: -0.02em;
  font-weight: 530;
}
.topline span,
.badge {
  font: 12px var(--mono);
}
.empty {
  flex: 1;
  flex-direction: column;
  justify-content: center;
  text-align: center;
  padding: 25px 10%;
  color: var(--soft);
}
.empty svg {
  color: var(--gold);
}
.response p,
.notes p {
  color: var(--sub);
  font-size: 14px;
  margin-top: 9px;
}
.response pre {
  white-space: pre-wrap;
  overflow-wrap: anywhere;
  color: #e5e5e5;
}
.events {
  padding: 0;
  list-style: none;
  margin: 9px 0;
}
.events li {
  font: 13px var(--mono);
  padding: 8px 0;
  border-bottom: 1px dashed #333;
}
time {
  width: 80px;
  font-size: 12px;
  color: var(--soft);
}
.greeting,
.greeting time {
  color: var(--gold);
}
small {
  margin-left: auto;
  font-size: 10px;
}
dl {
  border-top: 1px solid var(--hair);
  margin: 0;
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(100px, 1fr));
  gap: 12px;
  padding: 16px 18px;
}
dt {
  font-size: 12px;
  color: var(--soft);
}
dd {
  margin: 6px 0 0;
  font: 13px var(--mono);
}
.notes {
  margin-top: 30px;
  border-top: 1px solid var(--hair);
  padding-top: 24px;
  gap: 36px;
}
.notes a {
  font-size: 13px;
  margin-top: 12px;
  width: fit-content;
}
.status {
  position: absolute;
  clip-path: inset(50%);
  height: 1px;
  width: 1px;
  overflow: hidden;
}
@media (max-width: 930px) {
  .columns,
  .notes {
    grid-template-columns: minmax(0, 1fr);
  }
  .lab {
    max-width: 740px;
  }
  .snippet pre {
    min-height: 0;
  }
}
@media (max-width: 500px) {
  .examples {
    gap: 20px;
  }
  .request {
    padding: 12px;
  }
  .request code {
    font-size: 11px;
  }
  .events li {
    font-size: 11px;
    gap: 6px;
  }
  .events time {
    width: 65px;
    font-size: 10px;
  }
  .response {
    padding: 14px;
  }
  .run {
    padding: 6px 10px;
  }
}
</style>

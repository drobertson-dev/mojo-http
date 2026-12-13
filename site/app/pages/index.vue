<script setup>
import { ArrowRight, Check, Copy, Pause, Play, RotateCcw } from '@lucide/vue'
import { lines, start, end } from '../generated/ticker.json'
import { source } from '../generated/navigation.json'

definePageMeta({ alias: ['/docs'] })
useSeoMeta({
  title: 'Overview',
  description: 'See how a Mojo HTTP worker streams a response while serving another connection.',
})
const copied = ref(false)
const elapsed = ref(0)
const playing = ref(false)
const duration = 4800
const stage = computed(() =>
  elapsed.value < 0.2
    ? 0
    : elapsed.value < 0.42
      ? 1
      : elapsed.value < 0.65
        ? 2
        : elapsed.value < 0.93
          ? 3
          : 4,
)
const status = [
  'Send the first line.',
  'The stream is waiting on a timer.',
  'The same worker answers another request.',
  'The timer is still running.',
  'Resume the stream and send the next line.',
]
const sendLine = lines.find(l => l.code.includes('await s.send'))?.number
const sleepLine = lines.find(l => l.code.includes('await sleep_ms'))?.number
const active = computed(() => elapsed.value === 0 ? sleepLine : [sendLine,sleepLine,-1,sleepLine,sendLine][stage.value])
const trail = ref()
const dot = ref()
let last, frame
function advance(now) {
  if (!playing.value) return
  elapsed.value = Math.min(1, elapsed.value + (now - last) / duration)
  last = now
  if (elapsed.value === 1) playing.value = false
  else frame = requestAnimationFrame(advance)
}
function play() {
  if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
    elapsed.value = elapsed.value >= 1 ? 0 : Math.min(1, elapsed.value + 0.25)
    return
  }
  if (playing.value) {
    playing.value = false
    cancelAnimationFrame(frame)
    return
  }
  if (elapsed.value >= 1) elapsed.value = 0
  last = performance.now()
  playing.value = true
  frame = requestAnimationFrame(advance)
}
watch(elapsed, (t) => {
  const point = trail.value.getPointAtLength(trail.value.getTotalLength() * t)
  dot.value.setAttribute('cx', point.x)
  dot.value.setAttribute('cy', point.y)
})
onUnmounted(() => cancelAnimationFrame(frame))
async function copy() {
  try {
    await navigator.clipboard.writeText(lines.map((l) => l.code).join('\n'))
  } catch {
    const selection = window.getSelection()
    selection.selectAllChildren(document.querySelector('.example pre'))
    return
  }
  copied.value = true
  setTimeout(() => (copied.value = false), 1600)
}
</script>

<template>
  <article class="intro">
    <div class="eyebrow"><span /> Mojo HTTP <i>/</i> Overview</div>
    <h1>Stream a <em>response</em></h1>
    <p class="lead">
      One worker can serve many connections. <code>GET /stream</code> sends a line every 200 ms.
      While it waits, the same worker can answer <code>GET /</code>.
    </p>
    <div class="example">
      <div class="bar">
        <a :href="source + 'examples/hello_server.mojo#L' + start + '-L' + end"
          ><img src="/mark.svg" width="16" height="15" alt="" />examples/hello_server.mojo</a
        ><span class="language">Mojo</span>
        <button aria-label="Copy snippet" @click="copy">
          <Check v-if="copied" :size="16" /><Copy v-else :size="16" />
        </button>
      </div>
      <pre><code><span v-for="l in lines" :key="l.number" class="row" :class="{lit: l.number === active}"><span class="line-no">{{l.number}}</span><span v-html="l.html"/></span></code></pre>
    </div>
    <section class="diagram" aria-label="One worker handling two requests">
      <div class="diagram-title">
        <h2>One worker, two requests</h2>
        <button
          @click="play"
          :aria-label="
            playing ? 'Pause timeline' : elapsed === 1 ? 'Replay timeline' : 'Play timeline'
          "
        >
          <Pause v-if="playing" :size="15" /><RotateCcw v-else-if="elapsed === 1" :size="15" /><Play
            v-else
            :size="14"
            fill="currentColor"
          />
          <span class="full-motion">{{
            playing ? 'Pause' : elapsed === 1 ? 'Replay' : elapsed ? 'Resume' : 'Play'
          }}</span
          ><span class="step-motion">Step</span>
        </button>
      </div>
      <div class="tracks">
        <div class="paths"><code>GET /stream</code><code>GET /</code></div>
        <div class="plot">
          <svg viewBox="0 0 580 112" preserveAspectRatio="none" aria-hidden="true">
            <path class="rail" d="M0 26H580 M0 86H580" />
            <path
              class="route"
              ref="trail"
              d="M0 26 H95 C183 26 163 86 241 86 H340 C419 86 397 26 485 26 H580"
            />
            <circle ref="dot" r="6" cy="26" cx="0" :opacity="elapsed > 0 && elapsed < 1 ? 1 : 0" />
          </svg>
          <span class="tick t0">tick 0</span><span class="wait">200 ms</span
          ><span class="tick t1">tick 1</span>
          <span class="answer" :class="{ answering: stage === 2 }">Hello, World!</span>
        </div>
      </div>
      <p class="caption" aria-live="polite">
        {{
          elapsed === 0
            ? 'The worker can answer a second request during the 200 ms wait.'
            : status[stage]
        }}
      </p>
    </section>
    <div class="actions">
      <NuxtLink class="cta" to="/docs/getting-started"
        >Build your first server <ArrowRight :size="16"
      /></NuxtLink>
      <NuxtLink to="/docs/architecture"
        >Explore the architecture <ArrowRight :size="15"
      /></NuxtLink>
    </div>
  </article>
</template>

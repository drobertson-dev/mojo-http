<script setup>
import { Pause, Play, RotateCcw } from '@lucide/vue'
const emit = defineEmits(['phase'])
// The ticker in hello_server sleeps after every send, including the last one.
// Each request keeps its own lane. The clock is slowed down for readability.
const time = ref(0)
const playing = ref(false)
const reduced = ref(false)
const stops = [0, 50, 100, 150, 200, 400, 600, 800, 900, 1000]
const phase = computed(() => {
  if (time.value === 1000) return 'end'
  if (time.value >= 100 && time.value < 150) return 'hello'
  return time.value % 200 < 40 ? 'send' : 'wait'
})
watch(phase, (p) => emit('phase', p))
const caption = computed(() => {
  const tick = Math.floor(time.value / 200)
  if (phase.value === 'end')
    return 'The final 200 ms wait finishes. The handler returns and closes the stream.'
  if (phase.value === 'hello')
    return 'The worker answers GET / on another connection. The stream stays asleep.'
  if (phase.value === 'send')
    return 'The worker sends tick ' + tick + ' on the streaming connection.'
  return tick === 4
    ? 'All five lines have gone out. The loop waits once more before returning.'
    : 'The timer is running. The worker can serve other requests until tick ' + (tick + 1) + '.'
})
let frame, start, media
function pause() {
  playing.value = false
  cancelAnimationFrame(frame)
}
function scrub(event) {
  pause()
  time.value = Number(event.target.value)
}
function update(now) {
  time.value = Math.min(1000, Math.floor((now - start) / 6))
  if (time.value === 1000) pause()
  else frame = requestAnimationFrame(update)
}
function play() {
  if (playing.value) return pause()
  if (reduced.value) {
    time.value = stops.find((t) => t > time.value) ?? 0
    return
  }
  if (time.value === 1000) time.value = 0
  start = performance.now() - time.value * 6
  playing.value = true
  frame = requestAnimationFrame(update)
}
function motion() {
  reduced.value = media.matches
  if (reduced.value) pause()
}
onMounted(() => {
  media = window.matchMedia('(prefers-reduced-motion: reduce)')
  motion()
  media.addEventListener('change', motion)
})
onBeforeUnmount(() => {
  pause()
  media?.removeEventListener('change', motion)
})
</script>

<template>
  <section class="diagram" aria-label="One worker handling two requests">
    <div class="diagram-title">
      <h2>One worker, two requests</h2>
      <button
        @click="play"
        :aria-label="
          reduced
            ? 'Step through timeline'
            : playing
              ? 'Pause timeline'
              : time === 1000
                ? 'Replay timeline'
                : 'Play timeline'
        "
      >
        <Pause v-if="playing" :size="15" />
        <RotateCcw v-else-if="time === 1000" :size="15" />
        <Play v-else :size="13" fill="currentColor" />
        <span class="full-motion">{{
          playing ? 'Pause' : time === 1000 ? 'Replay' : time ? 'Resume' : 'Play'
        }}</span>
        <span class="step-motion">Step</span>
      </button>
    </div>
    <div class="trace">
      <div class="lanes"><span>GET /stream</span><span>GET /</span></div>
      <div class="clock" :style="{ '--t': time / 10 + '%' }">
        <div class="ruler">
          <span v-for="i in 6" :key="i" :style="{ left: (i - 1) * 20 + '%' }">{{
            (i - 1) * 200
          }}</span>
        </div>
        <div class="sends">
          <span v-for="i in 5" :key="i" :class="{ sent: time >= (i - 1) * 200 }"
            >tick {{ i - 1 }}</span
          >
        </div>
        <div class="short"><span :class="{ sent: time >= 100 }">Hello, World!</span></div>
        <div class="cursor" />
        <input
          aria-label="Illustrated elapsed time in milliseconds"
          type="range"
          min="0"
          max="1000"
          :value="time"
          :aria-valuetext="time + ' ms'"
          @input="scrub"
        />
      </div>
      <span class="unit">ms</span>
    </div>
    <div class="explain">
      <time>{{ time }} ms</time>
      <p aria-live="polite">{{ caption }}</p>
    </div>
    <div class="foot">
      {{ reduced ? 'Illustrated timing · step by step' : 'Illustrated timing · 6× slower' }}
      <NuxtLink to="/playground?example=ticks">Playground example →</NuxtLink>
    </div>
  </section>
</template>
<style scoped>
.trace {
  position: relative;
  display: flex;
  gap: 25px;
  font: 12px var(--mono);
  margin: 14px 21px 19px 0;
  color: #c5c5c5;
}
.lanes,
.clock {
  padding-top: 26px;
}
.lanes {
  display: grid;
  grid-template-rows: 40px 40px;
  align-items: center;
}
.unit {
  position: absolute;
  top: 0;
  color: var(--soft);
}
.clock {
  flex: 1;
  min-width: 0;
  position: relative;
  background: repeating-linear-gradient(to right, #ffffff17 0 1px, transparent 1px 20%) bottom
    left / 100% calc(100% - 25px) no-repeat;
  border-bottom: 1px solid #343434;
}
.ruler span {
  font-size: 11px;
  position: absolute;
  top: 0;
  transform: translateX(-50%);
  color: var(--soft);
}
.sends,
.short {
  display: grid;
  grid-template-columns: repeat(5, 1fr);
  align-items: center;
  height: 40px;
}
.sends span,
.short span {
  border: 1px dashed #454545;
  border-radius: 5px;
  padding: 4px 7px;
  white-space: nowrap;
  width: fit-content;
  color: #9d9d9d;
  transition: color 0.15s;
}
.sends span.sent {
  border: 1px solid #78613a;
  background: #2b2417;
  color: var(--gold);
}
.short {
  display: flex;
  padding-left: 10%;
  border-top: 1px solid #282828;
}
.short span.sent {
  background: #292929;
  border: 1px solid #585858;
  color: #eee;
}
.cursor {
  width: 1px;
  position: absolute;
  left: var(--t);
  top: 21px;
  bottom: -1px;
  background: var(--gold);
  box-shadow: 0 0 6px #ebc67544;
}
.cursor:before {
  content: '';
  position: absolute;
  top: 0;
  left: -3px;
  border: 3.5px solid transparent;
  border-top: 5px solid var(--gold);
}
input {
  margin: 0;
  position: absolute;
  inset: 0;
  width: 100%;
  height: 100%;
  cursor: ew-resize;
  opacity: 0;
}
.clock:focus-within {
  outline: 1px solid var(--gold);
  outline-offset: 6px;
}
.explain,
.foot {
  display: flex;
  font-size: 13px;
  color: var(--sub);
  gap: 16px;
}
.explain time {
  font: 12px/1.7 var(--mono);
  color: var(--gold);
  width: 88px;
  flex: none;
}
.foot {
  justify-content: space-between;
  margin-top: 8px;
  font-size: 12px;
  color: var(--soft);
  flex-wrap: wrap;
  gap: 6px;
}
.foot a {
  color: var(--gold);
}
@media (max-width: 620px) {
  .trace {
    margin-right: 12px;
    gap: 12px;
    font-size: 10px;
  }
  .ruler span {
    font-size: 9px;
  }
  .sends span {
    font-size: 9px;
    padding: 5px 2px;
    letter-spacing: -0.04em;
  }
  .explain {
    gap: 12px;
    font-size: 12px;
  }
  .explain time {
    width: 66px;
    font-size: 11px;
  }
}
@media (max-width: 355px) {
  .sends span {
    font-size: 8px;
    padding: 5px 1px;
  }
}
</style>

<script setup>
import { ArrowRight, Play, Pause, RotateCcw } from '@lucide/vue'
import { data, format, observed } from '../../utils/measurements'
useSeoMeta({
  title: 'Load replay',
  description:
    'Follow measured throughput, latency, CPU and memory from a single Mojo HTTP worker.',
})

const route = useRoute()
const workload = ref('scores')
const connections = ref(32)
const step = ref(3)
const running = ref(false)
const series = computed(() => data.runs[workload.value][connections.value])
const selected = computed(() => series.value[step.value])
const maximum = computed(() => series.value.at(-1).offered)
const measures = [
  { key: 'rps', name: 'Completed', unit: 'req/s', value: (v) => format(v) },
  { key: 'p99', name: 'p99 latency', unit: 'ms', value: (v) => format(v, 2) },
  { key: 'cpu', name: 'Server CPU', unit: '%', value: (v) => format(v, 1) },
  { key: 'rssKiB', name: 'Peak RSS', unit: 'MiB', value: (v) => format(v / 1024, 2) },
]
const charts = computed(() =>
  measures.map((m) => {
    const values = series.value.map((row) => row[m.key])
    const top = Math.max(...values, m.key === 'cpu' ? 100 : 0)
    const points = values.map((v, i) => [(i * 180) / (values.length - 1), 34 - (31 * v) / top])
    return { ...m, points, line: points.map((p) => p.join(',')).join(' ') }
  }),
)
const compact = (v) => (v >= 1000 ? v / 1000 + 'k' : v)
let timer,
  initial = true
function pause() {
  clearInterval(timer)
  running.value = false
}
function seek(index) {
  initial = false
  pause()
  step.value = Number(index)
}
function play() {
  if (running.value) return pause()
  if (step.value === series.value.length - 1 || initial) step.value = 0
  initial = false
  running.value = true
  timer = setInterval(() => {
    step.value++
    if (step.value === series.value.length - 1) pause()
  }, 1250)
}
function fromLink() {
  const { handler, conns, rate } = route.query
  if (Object.keys(data.paths).includes(handler)) workload.value = handler
  if (data.connections.includes(Number(conns))) connections.value = Number(conns)
  const index = series.value.findIndex((r) => r.offered === Number(rate))
  if (index >= 0) seek(index)
}
onMounted(fromLink)
watch(() => route.query, fromLink)
watch([workload, connections], pause)
onBeforeUnmount(pause)
</script>

<template>
  <div>
    <div class="eyebrow"><span />Recorded locally <i>/</i> {{ data.date }}</div>
    <h1>Load <em>replay</em></h1>
    <p class="lead">
      How much work can one worker finish as traffic rises? Pick a handler and move through nine
      measured rates, from 500 to 90,000 requests per second.
    </p>
    <section class="bench-box" aria-label="Recorded load">
      <LoadSettings v-model:workload="workload" v-model:connections="connections">
        <button class="bench-go" @click="play">
          <Pause v-if="running" :size="14" /><RotateCcw
            v-else-if="step === series.length - 1"
            :size="14"
          /><Play v-else :size="14" fill="currentColor" />{{
            running ? 'Pause' : step === series.length - 1 ? 'Replay' : 'Play'
          }}
        </button>
      </LoadSettings>
      <div class="plot">
        <div class="plot-title">
          <div class="bench-tags">
            <span>GET {{ data.paths[workload] }}</span> Single worker · HTTP/1.1
          </div>
          <div class="legend"><span>Offered</span><span>Completed</span></div>
        </div>
        <div class="bars">
          <button
            v-for="(row, i) of series"
            :key="row.offered"
            :aria-pressed="i === step"
            :aria-label="
              format(row.offered) + ' offered, ' + format(row.rps) + ' completed per second'
            "
            @click="seek(i)"
          >
            <span class="target" :style="{ height: (row.offered / maximum) * 100 + '%' }" />
            <span class="rate" :style="{ height: Math.min(row.rps / maximum, 1) * 100 + '%' }" />
            <span class="tick">{{ compact(row.offered) }}</span>
          </button>
        </div>
        <input
          aria-label="Offered requests per second"
          type="range"
          min="0"
          :max="series.length - 1"
          :value="step"
          :aria-valuetext="format(selected.offered) + ' requests per second'"
          @input="seek($event.target.value)"
        />
      </div>
      <div class="readings">
        <div v-for="chart of charts" :key="chart.key">
          <span>{{ chart.name }}</span>
          <strong
            >{{ chart.value(selected[chart.key]) }} <small>{{ chart.unit }}</small></strong
          >
          <svg viewBox="-4 -2 188 41" aria-hidden="true" fill="none" stroke="currentColor">
            <polyline :points="chart.line" stroke-width="1.6" stroke-linejoin="round" />
            <circle
              :cx="chart.points[step][0]"
              :cy="chart.points[step][1]"
              r="3.5"
              fill="currentColor"
            />
          </svg>
        </div>
      </div>
      <div class="verdict">
        <strong>{{ format(selected.offered) }} req/s offered</strong>
        <span v-if="observed(selected)"
          >Completed at least 98% of the offered rate. Check p99 before increasing traffic.</span
        >
        <span v-else
          >Throughput fell {{ format(100 * (1 - selected.rps / selected.offered), 1) }}% below the
          target. The client had to wait for queued requests.</span
        >
      </div>
    </section>
    <LoadMethod />
    <div class="bench-more">
      <div>
        <h2>What would your traffic cost?</h2>
        <p>
          Take this handler, rate and connection count into the calculator to check the CPU budget
          for one worker.
        </p>
        <NuxtLink
          :to="{
            path: '/benchmarks/capacity',
            query: { handler: workload, conns: connections, rate: selected.offered },
          }"
          >Estimate capacity <ArrowRight :size="15"
        /></NuxtLink>
      </div>
      <div>
        <h2>Try the same handler</h2>
        <p>
          Inspect the Mojo source and the HTTP response. This recording uses the same routes as the
          playground.
        </p>
        <NuxtLink :to="'/playground?example=' + workload"
          >Open playground <ArrowRight :size="15"
        /></NuxtLink>
      </div>
    </div>
  </div>
</template>
<style scoped>
.plot {
  background: #111;
  padding: 18px 24px 15px;
}
.plot-title,
.legend,
.verdict {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 10px 18px;
}
.plot-title {
  justify-content: space-between;
}
.legend,
.readings span {
  color: var(--sub);
  font-size: 13px;
}
.legend span::before {
  content: '';
  display: inline-block;
  width: 9px;
  height: 9px;
  background: #424242;
  border-radius: 2px;
  margin-right: 7px;
}
.legend span + span::before {
  background: var(--gold);
}
.bars {
  display: grid;
  grid-template-columns: repeat(9, 1fr);
  height: 158px;
  background: repeating-linear-gradient(to bottom, #292929 0 1px, transparent 1px 25%);
  margin: 25px 0 38px;
  border-bottom: 1px solid #484848;
}
.bars button {
  position: relative;
  width: 100%;
  color: var(--soft);
  font: 12px var(--mono);
}
.bars button[aria-pressed='true'],
.bars button:hover {
  color: var(--gold);
  background: #eac57909;
}
.bars span {
  position: absolute;
  bottom: 0;
  min-height: 2px;
  border-radius: 4px 4px 0 0;
}
.target,
.rate {
  left: 22%;
  width: 56%;
  background: #393939;
}
.rate {
  left: 31%;
  width: 38%;
  background: #987844;
}
.bars button[aria-pressed='true'] .rate,
.bars button:hover .rate {
  background: linear-gradient(#ffdf9c, #c08b3c);
}
.bars .tick {
  bottom: -26px;
  left: 0;
  right: 0;
}
input {
  margin: 0 calc(100% / 18 - 8px);
  width: calc(100% * 8 / 9 + 16px);
  cursor: pointer;
  accent-color: var(--gold);
}
.readings {
  display: grid;
  grid-template-columns: repeat(4, 1fr);
  gap: 1px;
  border-block: 1px solid var(--hair);
  background: var(--hair);
}
.readings div {
  display: grid;
  padding: 14px 20px;
  background: #171717;
  min-width: 0;
}
.readings strong {
  color: var(--ink);
  font: 500 clamp(17px, 2vw, 24px) / 1.6 var(--mono);
  letter-spacing: -0.04em;
  white-space: nowrap;
}
.readings small {
  font: 12px var(--mono);
  color: var(--soft);
}
.readings svg {
  margin: 12px 0 3px;
  color: var(--gold);
  width: 100%;
  max-height: 44px;
}
.verdict {
  font-size: 14px;
  padding: 16px 22px;
  color: var(--sub);
}
.verdict strong {
  color: var(--gold);
  font-weight: 500;
}
@media (max-width: 800px) {
  .readings {
    grid-template-columns: repeat(2, 1fr);
  }
  .readings div {
    padding: 10px 14px;
  }
  .readings svg {
    max-height: 32px;
  }
  .plot {
    padding: 14px;
  }
  .verdict {
    padding: 14px;
  }
}
@media (max-width: 510px) {
  .bars {
    height: 120px;
  }
  .bars button {
    font-size: 10px;
  }
  .bars .target {
    width: 75%;
    left: 12.5%;
  }
  .bars .rate {
    width: 50%;
    left: 25%;
  }
  .readings div {
    padding: 10px;
  }
  .readings small {
    font-size: 10px;
  }
}
</style>

<script setup>
import { ArrowRight, Info } from '@lucide/vue'
import { data, format, capacity } from '../../utils/measurements'
useSeoMeta({
  title: 'Capacity calculator',
  description:
    'Estimate CPU for one Mojo HTTP worker against measured request rates and connection counts.',
})
const route = useRoute()
const workload = ref('scores')
const connections = ref(32)
const peak = ref(10000)
const reserve = ref(30)
const rows = computed(() => data.runs[workload.value][connections.value])
const result = computed(() => capacity(rows.value, peak.value, reserve.value))
const sample = computed(() => result.value.sample)
function fromLink() {
  const { handler, conns, rate } = route.query
  if (Object.keys(data.paths).includes(handler)) workload.value = handler
  if (data.connections.includes(Number(conns))) connections.value = Number(conns)
  if (rows.value.some((r) => r.offered === Number(rate))) peak.value = Number(rate)
}
onMounted(fromLink)
watch(() => route.query, fromLink)
</script>
<template>
  <div>
    <div class="eyebrow"><span />One worker <i>/</i> CPU budget</div>
    <h1>Capacity <em>calculator</em></h1>
    <p class="lead">
      Would your peak traffic fit on one core? Choose the closest workload, set the number of open
      connections and decide how much CPU to leave free.
    </p>
    <div class="bench-box">
      <LoadSettings v-model:workload="workload" v-model:connections="connections">
        <div class="bench-tags">
          <span>GET {{ data.paths[workload] }}</span>
        </div>
      </LoadSettings>
      <div class="calculator">
        <div class="inputs">
          <label for="peak">Peak requests per second</label>
          <input
            id="peak"
            type="number"
            min="1"
            step="1"
            inputmode="numeric"
            v-model.number="peak"
          />
          <div class="rates">
            <button
              v-for="r in [500, 5000, 20000, 50000]"
              :key="r"
              :aria-pressed="peak === r"
              @click="peak = r"
            >
              {{ format(r) }}
            </button>
          </div>
          <label for="reserve"
            >CPU to keep free <span>{{ reserve }}%</span></label
          >
          <input
            id="reserve"
            type="range"
            min="10"
            max="60"
            step="5"
            v-model.number="reserve"
            :aria-valuetext="reserve + ' percent'"
          />
          <div class="edges"><span>10%</span><span>60%</span></div>
        </div>
        <div class="estimate" role="status">
          <template v-if="!result.error">
            <div class="gauge">
              <svg viewBox="0 0 240 131" aria-hidden="true">
                <path d="M14 120a106 106 0 0 1 212 0" pathLength="100" stroke="#444" />
                <path
                  d="M14 120a106 106 0 0 1 212 0"
                  pathLength="100"
                  stroke="#282828"
                  :stroke-dasharray="result.budget + ' 100'"
                />
                <path
                  d="M14 120a106 106 0 0 1 212 0"
                  pathLength="100"
                  stroke="var(--gold)"
                  :stroke-dasharray="Math.min(100, result.demand) + ' 100'"
                />
                <path
                  d="M120 0v29"
                  :transform="'rotate(' + (result.budget - 50) * 1.8 + ' 120 120)'"
                  stroke="#fff"
                  stroke-width="2"
                />
              </svg>
              <strong>{{ format(result.demand, 1) }}%</strong>
              <span>of one core</span>
            </div>
            <h2>{{ result.fits ? 'Within' : 'Above' }} your {{ result.budget }}% CPU budget</h2>
            <p>{{ format(peak) }} req/s × {{ format(sample.cpuUs, 2) }} µs of CPU per request</p>
          </template>
          <template v-else>
            <Info :size="26" />
            <h2>Estimate unavailable</h2>
            <p>{{ result.error }}</p>
          </template>
        </div>
      </div>
      <div v-if="sample" class="source">
        <span>Measured at {{ format(sample.offered) }} req/s offered</span>
        <b>{{ format(sample.rps) }} req/s served</b>
        <b>{{ format(sample.p99, 2) }} ms p99</b>
        <b>{{ format(sample.rssKiB / 1024, 2) }} MiB peak RSS</b>
      </div>
    </div>
    <div class="bench-more">
      <div>
        <h2>Where the estimate comes from</h2>
        <p>
          We use the first recorded rate at or above your peak with the same handler and connection
          count. CPU per request is server CPU time divided by completed requests. We skip estimates
          when throughput falls below 98% of the offered rate.
        </p>
        <NuxtLink
          :to="{
            path: '/benchmarks/replay',
            query: { handler: workload, conns: connections, rate: sample?.offered },
          }"
          >See the recorded run <ArrowRight :size="15"
        /></NuxtLink>
      </div>
      <div>
        <h2>Before you choose a server</h2>
        <p>
          The white tick marks your CPU budget. Check the measured p99 against your latency target.
          This recording predates the connection memory budget. Peak RSS covers the server process.
          The budget in a limited container also counts socket buffers and other processes.
        </p>
        <NuxtLink to="/docs/deploying#memory">Memory budget <ArrowRight :size="15" /></NuxtLink>
      </div>
    </div>
    <LoadMethod />
  </div>
</template>
<style scoped>
.calculator {
  display: grid;
  grid-template-columns: 1fr 1.1fr;
}
.inputs,
.estimate {
  padding: clamp(20px, 3.5vw, 42px);
}
.inputs {
  display: flex;
  flex-direction: column;
  justify-content: center;
}
label,
.edges,
.source,
.rates {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}
label {
  font-size: 14px;
  font-weight: 500;
}
label span {
  font: 14px var(--mono);
  color: var(--gold);
}
input {
  accent-color: var(--gold);
  width: 100%;
  min-width: 0;
  cursor: pointer;
  margin: 12px 0 4px;
}
input[type='number'] {
  cursor: text;
  padding: 11px 15px;
  background: #101010;
  color: var(--ink);
  border: 1px solid #434343;
  font: 24px var(--mono);
  border-radius: 8px;
}
.rates {
  flex-wrap: wrap;
  margin: 8px 0 27px;
}
.rates button {
  flex: 1;
  font: 12px var(--mono);
  padding: 7px;
  background: #202020;
  color: var(--sub);
  border: 1px solid #353535;
  border-radius: 5px;
}
.rates button:hover,
.rates button[aria-pressed='true'] {
  color: var(--gold);
  border-color: #816638;
}
.edges {
  color: var(--soft);
  font: 11px var(--mono);
}
.estimate {
  display: flex;
  min-height: 300px;
  flex-direction: column;
  align-items: center;
  text-align: center;
  justify-content: center;
  background:
    radial-gradient(#ffffff0f 0.8px, transparent 1px) center/15px 15px,
    #101010;
  border-left: 1px solid var(--hair);
}
.gauge {
  width: min(100%, 240px);
  position: relative;
  display: grid;
  place-items: center;
}
.gauge svg {
  width: 100%;
  fill: none;
  stroke-width: 14px;
}
.gauge strong,
.gauge span {
  position: absolute;
  bottom: 15%;
  font: 500 35px var(--mono);
  letter-spacing: -0.055em;
}
.gauge span {
  font: 13px var(--mono);
  letter-spacing: 0;
  bottom: 1%;
  color: var(--sub);
}
.estimate h2 {
  font-size: 18px;
  font-weight: 520;
  letter-spacing: -0.02em;
  margin-top: 17px;
}
.estimate p {
  margin-top: 8px;
  color: var(--sub);
  font-size: 14px;
  max-width: 330px;
}
.source {
  border-top: 1px solid var(--hair);
  padding: 17px 22px;
  color: var(--sub);
  flex-wrap: wrap;
  font-size: 13px;
}
.source b {
  font: 13px var(--mono);
  color: var(--ink);
}
@media (max-width: 760px) {
  .calculator {
    grid-template-columns: minmax(0, 1fr);
  }
  .estimate {
    border: 0;
    border-top: 1px solid var(--hair);
    min-height: 254px;
  }
  .source {
    display: grid;
  }
  .inputs {
    padding: 18px;
  }
  .rates {
    gap: 4px;
  }
  .rates button {
    font-size: 11px;
    padding: 6px 3px;
  }
}
</style>

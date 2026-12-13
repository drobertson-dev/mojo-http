<script setup>
import { ArrowUpRight } from '@lucide/vue'
import runs from '../arena.json'
useSeoMeta({
  title: 'Benchmarks',
  description:
    'Official HttpArena results for Mojo HTTP 0.0.5 by profile, connection count and server configuration.',
})
const stack = ref('Direct')
const rows = computed(() => runs.filter((r) => r[0] === stack.value))
const n = (value) => value.toLocaleString('en-US')
// Only chart profiles for which the same stack ran at several loads.
const profiles = computed(() => {
  const names = rows.value.map((r) => r[1])
  return [...new Set(names.filter((name, i) => names.indexOf(name) !== i))]
})
const selected = ref('baseline-h2c')
const profile = computed({
  get: () => (profiles.value.includes(selected.value) ? selected.value : profiles.value[0]),
  set: (value) => {
    selected.value = value
  },
})
const plot = computed(() =>
  rows.value
    .filter((r) => r[1] === profile.value)
    .map((r) => ({
      label: n(r[2]),
      value: r[3],
      display: n(r[3]),
    })),
)
</script>
<template>
  <article class="report">
    <div class="eyebrow"><span />HttpArena <i>/</i> 30 November 2026</div>
    <h1>Benchmark <em>results</em></h1>
    <p class="lead">
      HttpArena tested Mojo HTTP <code>v0.0.5</code> on a 64-core machine across 26 distinct
      profiles. Pick a configuration and see how throughput varied with the number of connections.
    </p>
    <div class="choices">
      <div class="switch">
        <button
          v-for="s in ['Direct', 'nginx']"
          :key="s"
          :aria-pressed="s === stack"
          @click="stack = s"
        >
          {{ s }}
        </button>
      </div>
      <a
        target="_blank"
        rel="noopener"
        href="https://github.com/http-arena/HttpArena/pull/1893#issuecomment-7278567672"
        >Official run <ArrowUpRight :size="15"
      /></a>
    </div>
    <figure v-if="plot.length > 1">
      <figcaption>
        <label for="profile">Throughput by connection count</label>
        <select id="profile" aria-label="Profile with multiple connection counts" v-model="profile">
          <option v-for="name in profiles" :key="name">{{ name }}</option>
        </select>
      </figcaption>
      <div class="keys"><span>Connections</span><span>Requests/s</span></div>
      <MetricBars :rows="plot" />
    </figure>
    <h2>All {{ stack === 'Direct' ? 'direct' : stack }} results</h2>
    <div class="data">
      <table>
        <thead>
          <tr>
            <th>Profile</th>
            <th>Connections</th>
            <th>Requests/s</th>
          </tr>
        </thead>
        <tbody>
          <tr v-for="r in rows" :key="r.join('-')">
            <td>{{ r[1] }}</td>
            <td>{{ n(r[2]) }}</td>
            <td>{{ n(r[3]) }}</td>
          </tr>
        </tbody>
      </table>
    </div>
    <p class="note">
      Rates follow HttpArena’s RPS column. Compare runs with the same workload and connection count.
      See the <NuxtLink to="/changelog/0.0.5">v0.0.5 release notes</NuxtLink> for the changes in
      this build.
    </p>
  </article>
</template>
<style scoped>
figure {
  margin: 17px 0 35px;
  padding: 20px 23px 23px;
  border: 1px solid #343434;
  border-radius: 12px;
  background: #151515;
}
figcaption,
.keys {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  flex-wrap: wrap;
}
figcaption {
  font-size: 16px;
  font-weight: 500;
  letter-spacing: -0.025em;
}
select {
  font: 12px var(--mono);
  border: 1px solid #404040;
  border-radius: 6px;
  padding: 7px 9px;
  background: #222;
  color: var(--ink);
  cursor: pointer;
}
.keys {
  margin: 21px 0 12px;
  color: var(--soft);
  font: 12px var(--mono);
}
h2 {
  font-size: 20px;
  font-weight: 500;
  letter-spacing: -0.025em;
}
.data {
  margin-top: 8px;
}
@media (max-width: 540px) {
  figure {
    padding: 16px;
  }
  select {
    width: 100%;
  }
}
</style>

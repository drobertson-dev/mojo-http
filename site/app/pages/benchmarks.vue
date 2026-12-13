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
</script>
<template>
  <article class="report">
    <div class="eyebrow"><span />HttpArena <i>/</i> 30 November 2026</div>
    <h1>Benchmark <em>results</em></h1>
    <p class="lead">
      HttpArena tested Mojo HTTP <code>v0.0.5</code> on a 64-core machine across 26 distinct
      profiles. Choose the server configuration to see each measurement.
    </p>
    <div class="choices">
      <div class="switch">
        <button
          v-for="s in ['Direct', 'nginx', 'Caddy']"
          :key="s"
          :aria-pressed="s === stack"
          @click="stack = s"
        >
          {{ s }}
        </button>
      </div>
      <a href="https://github.com/http-arena/HttpArena/pull/1893#issuecomment-7278567672"
        >Official run <ArrowUpRight :size="15"
      /></a>
    </div>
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
      The <a href="https://github.com/http-arena/HttpArena/pull/1893">submission</a> describes the
      direct and proxy configurations.
    </p>
  </article>
</template>

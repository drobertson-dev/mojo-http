<script setup>
import { containerBudget } from '../utils/memory'

const sizes = [
  { name: '512 MiB', limit: 512, held: 300 },
  { name: '1 GiB', limit: 1024, held: 0 },
  { name: '4 GiB', limit: 4096, held: 3200 },
]
const size = ref(sizes[0])
const held = ref(size.value.held)
const budget = computed(() => containerBudget(size.value.limit, held.value))
function selectSize(s) {
  size.value = s
  held.value = s.held
}
</script>

<template>
  <figure class="visual">
    <div class="heading">
      <strong>Automatic memory budget</strong>
      <div class="switch" role="group" aria-label="Container limit">
        <button
          v-for="s in sizes"
          :key="s.limit"
          :aria-pressed="size.limit === s.limit"
          @click="selectSize(s)"
        >
          {{ s.name }}
        </button>
      </div>
    </div>
    <div class="body">
      <label>
        <span
          >Held before the first connection <b>{{ held }} MiB</b></span
        >
        <input
          type="range"
          min="0"
          :max="size.limit"
          step="4"
          v-model.number="held"
          :aria-valuetext="held + ' MiB'"
        />
      </label>
      <div class="bar-chart" aria-hidden="true">
        <i :style="{ width: (held / size.limit) * 100 + '%' }" />
        <i :style="{ width: (budget.room / size.limit) * 100 + '%' }" />
        <i :style="{ width: (budget.reserve / size.limit) * 100 + '%' }" />
      </div>
      <ul>
        <li>
          Already held <b>{{ held }} MiB</b>
        </li>
        <li>
          Room to grow <b>{{ budget.room }} MiB</b>
        </li>
        <li>
          Headroom <b>{{ budget.reserve }} MiB</b>
        </li>
      </ul>
    </div>
    <figcaption aria-live="polite">
      <template v-if="budget.room">
        The threshold is <b>{{ budget.threshold }} MiB</b>. Further allocations by any process in
        this container count towards the remaining {{ budget.room }} MiB.
      </template>
      <template v-else
        >The container is already at its limit. There is no room for new connections.</template
      >
    </figcaption>
  </figure>
</template>

<style scoped>
.visual {
  margin: 24px 0;
  background: #151515;
  border: 1px solid #363636;
  border-radius: 12px;
  color: var(--sub);
  font-size: 14px;
}
.heading,
label span,
ul,
li,
.bar-chart {
  display: flex;
  align-items: center;
}
.heading,
label span,
ul {
  flex-wrap: wrap;
  justify-content: space-between;
  gap: 8px 16px;
}
.heading,
figcaption {
  padding: 13px 18px;
}
.heading {
  border-bottom: 1px solid var(--hair);
  font-size: 15px;
  color: var(--ink);
}
strong {
  font-weight: 520;
}
.switch button {
  padding: 5px 9px;
  font: 12px var(--mono);
}
.body {
  padding: 20px 18px;
  background: #111;
}
input {
  width: 100%;
  margin: 10px 0 22px;
  accent-color: var(--gold);
}
.bar-chart {
  height: 25px;
  border-radius: 5px;
  overflow: hidden;
}
i {
  height: 100%;
}
ul {
  padding: 0;
  margin: 14px 0 0;
  font-size: 13px;
}
li {
  gap: 8px;
}
li::before {
  content: '';
  width: 10px;
  height: 10px;
  border-radius: 2px;
}
i:first-child,
li:first-child::before {
  background: #929292;
}
i:nth-child(2),
li:nth-child(2)::before {
  background: var(--gold);
}
i:last-child,
li:last-child::before {
  background: repeating-linear-gradient(125deg, #505050 0 2px, #292929 2px 5px);
}
b {
  font: 500 13px var(--mono);
  color: var(--ink);
}
figcaption {
  border-top: 1px solid var(--hair);
}
figcaption b {
  color: var(--gold);
}
</style>

<script setup>
import { ChartNoAxesColumn, Grid2X2, Activity, Calculator } from '@lucide/vue'

const tabs = [
  ['HttpArena', '/benchmarks', ChartNoAxesColumn],
  ['Protocol race', '/benchmarks/race', Grid2X2],
  ['Load replay', '/benchmarks/replay', Activity],
  ['Capacity', '/benchmarks/capacity', Calculator],
]
</script>
<template>
  <article class="report performance">
    <nav aria-label="Benchmarks" class="bench-nav">
      <NuxtLink v-for="[name, path, icon] in tabs" :key="path" :to="path">
        <component :is="icon" :size="16" />{{ name }}
      </NuxtLink>
    </nav>
    <NuxtPage />
  </article>
</template>

<style>
.performance {
  max-width: 1060px;
  padding-top: 22px;
}
.bench-nav,
.bench-nav a,
.bench-toolbar,
.bench-go,
.bench-more a,
.bench-tags {
  display: flex;
  align-items: center;
}
.bench-nav {
  border-bottom: 1px solid var(--hair);
  gap: clamp(18px, 3vw, 40px);
  margin-bottom: 40px;
  color: var(--sub);
  font-size: 14px;
}
.bench-nav a {
  padding: 12px 0;
  border-bottom: 2px solid transparent;
  gap: 8px;
  margin-bottom: -1px;
}
.bench-nav .router-link-exact-active {
  color: var(--gold);
  border-bottom-color: currentColor;
}
.performance .lead {
  max-width: 740px;
  margin-bottom: 28px;
}
.bench-box {
  border: 1px solid #373737;
  border-radius: 14px;
  background: #151515;
  overflow: hidden;
}
.bench-toolbar {
  gap: 16px;
  padding: 16px 20px;
  justify-content: space-between;
  flex-wrap: wrap;
  border-bottom: 1px solid var(--hair);
}
.bench-toolbar .switch {
  padding: 3px;
  border: 1px solid #343434;
}
.bench-toolbar .switch button {
  padding: 6px 12px;
  font-size: 13px;
}
.bench-go {
  font-weight: 550;
  font-size: 13px;
  background: var(--gold);
  color: #21180b;
  gap: 8px;
  border-radius: 6px;
  line-height: 20px;
  padding: 8px 15px;
}
.bench-go:hover {
  background: #f8dca3;
  color: #21180b;
}
.bench-go:disabled {
  opacity: 0.6;
}
.bench-tags {
  gap: 8px 20px;
  flex-wrap: wrap;
  color: var(--soft);
  font: 12px/1.6 var(--mono);
}
.bench-tags span:first-child {
  color: var(--gold);
}
.bench-more {
  display: grid;
  grid-template-columns: 1fr 1fr;
  gap: 34px;
  margin-top: 30px;
  border-top: 1px solid var(--hair);
  padding-top: 24px;
}
.bench-more h2 {
  font-size: 16px;
  letter-spacing: -0.015em;
  font-weight: 550;
  margin-bottom: 8px;
}
.bench-more p,
.bench-how {
  font-size: 14px;
  color: var(--sub);
  line-height: 1.7;
}
.bench-more a {
  color: var(--gold);
  gap: 8px;
  font-size: 14px;
  margin-top: 13px;
  width: fit-content;
}
.bench-more a:hover {
  text-decoration: underline;
}
.bench-how {
  margin-top: 20px;
}
.bench-how summary {
  width: fit-content;
  font-weight: 500;
  cursor: pointer;
  color: var(--ink);
}
.bench-how p {
  margin-top: 8px;
  max-width: 85ch;
}
@media (max-width: 680px) {
  .bench-more {
    grid-template-columns: 1fr;
    gap: 20px;
    margin-top: 22px;
  }
  .bench-nav {
    font-size: 12px;
    gap: 0;
    justify-content: space-between;
    margin-bottom: 30px;
  }
  .bench-nav a {
    flex-direction: column;
    gap: 6px;
  }
  .bench-toolbar {
    padding: 12px;
    gap: 10px;
  }
}
@media (max-width: 379px) {
  .bench-nav {
    font-size: 11px;
  }
}
</style>

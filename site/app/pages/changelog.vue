<script setup>
import { ArrowRight, Activity } from '@lucide/vue'
import { versions } from '../utils/releases'
const pending = versions.find((r) => !r.date)
const published = versions.filter((r) => r.date)
useSeoMeta({ title: 'Changelog', description: 'Release notes, fixes and changes to Mojo HTTP.' })
</script>
<template>
  <article class="report journal">
    <ReleaseSky />
    <header class="opening-log">
      <div class="eyebrow"><span /> Mojo HTTP <i>/</i> Releases</div>
      <h1>Change<em>log</em></h1>
      <p class="lead">What’s new in Mojo HTTP.</p>
      <NuxtLink v-if="pending" :to="pending.path" class="pending">
        <span class="pin" /> Unreleased changes <ArrowRight :size="14" />
      </NuxtLink>
    </header>
    <div class="versions">
      <section v-for="r in published" :key="r.version" :id="'v' + r.version">
        <div class="stamp">
          <NuxtLink :to="r.path">{{ r.label }}</NuxtLink>
          <time :datetime="r.date">{{ r.dateLabel }}</time>
        </div>
        <div class="story">
          <h2>
            <NuxtLink :to="r.path">{{ r.title }}</NuxtLink>
          </h2>
          <figure v-if="r.version === '0.0.7'">
            <figcaption><Activity :size="17" />Memory per idle TLS connection</figcaption>
            <MetricBars
              highlight="v0.0.7"
              :rows="[
                { label: 'v0.0.6', value: 9.86, display: '9.86 KiB' },
                { label: 'v0.0.7', value: 7.51, display: '7.51 KiB' },
              ]"
            />
            <NuxtLink to="/docs/measurements#what-a-held-connection-keeps-2026-12-08"
              >400,000 connections on the development machine <ArrowRight :size="13"
            /></NuxtLink>
          </figure>
          <ul>
            <li v-for="point in r.points" :key="point">{{ point }}</li>
          </ul>
          <ReleaseLinks :entry="r" />
        </div>
      </section>
    </div>
  </article>
</template>
<style scoped>
.journal {
  position: relative;
  isolation: isolate;
  max-width: 1000px;
}
.opening-log {
  padding: 5px 0 42px;
}
.opening-log .lead {
  font-size: 16px;
  margin-top: 8px;
}
.pending {
  display: inline-flex;
  align-items: center;
  gap: 10px;
  border: 1px solid #424242;
  border-radius: 20px;
  background: #181818;
  padding: 6px 12px 6px 15px;
  margin-top: 20px;
  font-size: 13px;
  color: var(--ink);
}
.pending:hover {
  border-color: #977f53;
  color: var(--gold);
}
.pin {
  width: 6px;
  height: 6px;
  border-radius: 100%;
  background: var(--gold);
  box-shadow: 0 0 0 4px #eac57917;
}
.versions {
  border-top: 1px solid var(--hair);
}
.versions section {
  display: grid;
  grid-template-columns: 19% 1fr;
}
.stamp {
  align-self: start;
  position: sticky;
  top: calc(var(--top) + 24px);
  padding: 37px 0;
  font: 500 17px var(--mono);
  color: var(--gold);
}
.stamp time {
  display: block;
  color: var(--soft);
  font-size: 12px;
  margin-top: 8px;
  font-weight: 400;
}
.story {
  padding: 32px 0 42px clamp(24px, 3vw, 44px);
  border-left: 1px solid #363636;
  position: relative;
  min-width: 0;
}
.story::before {
  content: '';
  width: 8px;
  height: 8px;
  border-radius: 50%;
  border: 1.5px solid #bcbcbc;
  position: absolute;
  left: -5.5px;
  top: 43px;
  background: var(--bg);
  box-shadow: 0 0 0 6px var(--bg);
}
.versions section:first-child .story::before {
  border-color: var(--gold);
  background: var(--gold);
  box-shadow:
    0 0 0 5px #262217,
    0 0 22px #efc97d4a;
}
section + section .story::after {
  content: '';
  height: 1px;
  position: absolute;
  inset: 0 0 auto clamp(24px, 3vw, 44px);
  background: var(--hair);
}
h2 {
  font-size: clamp(23px, 2.2vw, 28px);
  line-height: 1.28;
  letter-spacing: -0.036em;
  font-weight: 500;
  text-wrap: balance;
}
ul {
  max-width: var(--measure);
  padding-left: 19px;
  color: #c8c8c8;
  line-height: 1.68;
  margin: 17px 0 22px;
}
li {
  padding-left: 4px;
  margin-top: 8px;
}
li::marker {
  color: var(--gold);
  font-size: 12px;
}
figure {
  padding: 18px 22px 14px;
  background: radial-gradient(ellipse at 90% 110%, #ffffff06, transparent), #151515;
  border: 1px solid #343434;
  border-radius: 11px;
  margin: 21px 0;
}
figcaption,
figure a {
  display: flex;
  align-items: center;
  gap: 9px;
}
figcaption {
  font-size: 14px;
  font-weight: 510;
  margin-bottom: 14px;
  letter-spacing: -0.01em;
}
figcaption svg {
  color: var(--gold);
}
figure a {
  font-size: 12px;
  color: var(--soft);
  margin-top: 13px;
  width: fit-content;
}
figure a:hover {
  color: var(--gold);
}
@media (max-width: 750px) {
  .opening-log {
    padding-bottom: 28px;
  }
  .versions section {
    display: block;
    border-left: 1px solid var(--hair);
    margin-left: 5px;
    padding-left: 23px;
  }
  .story {
    padding: 0 0 31px;
    border: 0;
  }
  .story::before {
    left: -28.5px;
    top: -29px;
  }
  section + section .story::after {
    display: none;
  }
  section + section .stamp {
    border-top: 1px solid var(--hair);
  }
  .stamp {
    position: static;
    display: flex;
    align-items: center;
    gap: 13px;
    font-size: 14px;
    padding: 27px 0 15px;
  }
  .stamp time {
    margin: 0;
  }
  figure {
    padding: 14px;
    margin: 17px 0;
  }
  ul {
    font-size: 14px;
  }
}
@media (max-width: 500px) {
  .journal h1 {
    font-size: clamp(36px, 10.6vw, 50px);
  }
  .opening-log .lead {
    font-size: 14px;
  }
  figcaption {
    font-size: 13px;
    line-height: 1.5;
  }
  .versions section {
    padding-left: 17px;
  }
  .story::before {
    left: -22.5px;
  }
}
</style>

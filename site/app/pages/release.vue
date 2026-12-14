<script setup>
import { ArrowLeft, ArrowRight, Search } from '@lucide/vue'
import { versions } from '../utils/releases'
definePageMeta({ path: '/changelog/:version', key: (route) => route.path })
const route = useRoute()
const i = versions.findIndex((v) => v.version === route.params.version)
if (i === -1) throw createError({ statusCode: 404, statusMessage: 'Release not found' })
const release = versions[i]
const { data: notes } = await readPage('release-' + release.version)
useSeoMeta({ title: release.label + ' release notes', description: release.title })
const query = ref('')
const expanded = ref(false)
const changes = computed(() => {
  const q = query.value.toLowerCase().trim()
  return notes.value.changes.filter(
    (c) => !q || (c.title + ' ' + c.html.replace(/<[^>]*>/g, '')).toLowerCase().includes(q),
  )
})
</script>
<template>
  <article class="report release-page">
    <NuxtLink class="back" to="/changelog"><ArrowLeft :size="16" />All releases</NuxtLink>
    <div v-if="release.date" class="byline">
      {{ release.label }}
      <time :datetime="release.date">{{ release.dateLabel }}</time>
    </div>
    <h1 :class="{ pending: !release.date }">{{ release.title }}</h1>
    <ReleaseLinks :entry="release" full />
    <div @click="contentClick">
      <p v-if="!release.date && release.headline" class="lead">{{ release.headline }}</p>
      <div class="prose" v-html="notes.intro" />
      <template v-if="notes.changes.length">
        <div class="tools" v-if="notes.changes.length > 1">
          <label v-if="notes.changes.length > 10"
            ><Search :size="15" /><input
              type="search"
              v-model="query"
              placeholder="Filter changes"
              aria-label="Filter changes"
          /></label>
          <span v-else>Changes</span>
          <button v-if="changes.length" @click="expanded = !expanded">
            {{ expanded ? 'Collapse all' : 'Expand all' }}
          </button>
        </div>
        <div v-if="!changes.length" class="empty" role="status">
          No changes match “{{ query }}”.
        </div>
        <details
          v-for="(change, index) in changes"
          :key="change.title + index"
          :open="expanded || notes.changes.length === 1"
        >
          <summary>{{ change.title }}</summary>
          <div class="prose" v-html="change.html" />
        </details>
      </template>
    </div>
    <nav class="actions" aria-label="More releases">
      <NuxtLink v-if="versions[i + 1]" :to="versions[i + 1].path"
        ><ArrowLeft :size="15" />{{ versions[i + 1].label }}</NuxtLink
      >
      <NuxtLink v-if="versions[i - 1]" :to="versions[i - 1].path"
        >{{ versions[i - 1].label }}<ArrowRight :size="15"
      /></NuxtLink>
    </nav>
  </article>
</template>
<style scoped>
.release-page {
  max-width: 780px;
}
.back,
.byline,
.tools,
label {
  display: flex;
  align-items: center;
  gap: 9px;
}
.back {
  color: var(--sub);
  font-size: 14px;
  width: fit-content;
}
.back:hover,
.tools button,
.tools button:hover,
summary:hover {
  color: var(--gold);
}
.byline {
  font: 14px var(--mono);
  gap: 18px;
  color: var(--gold);
  margin: 40px 0 20px;
}
time {
  color: var(--soft);
  font-size: 12px;
}
.pending {
  margin-top: 36px;
}
h1 {
  font-size: clamp(38px, 5vw, 62px);
}
.release-links {
  margin: 20px 0 24px;
}
.tools {
  justify-content: space-between;
  font-size: 14px;
  margin-top: 26px;
  border-top: 1px solid var(--hair);
  padding: 18px 0;
}
label {
  border: 1px solid #343434;
  border-radius: 7px;
  padding: 6px 10px;
  color: #ccc;
  max-width: 64%;
  background: #191919;
}
input {
  min-width: 0;
  width: 100%;
  color: var(--ink);
}
details {
  border-top: 1px solid #353535;
}
details .prose {
  padding: 0 16px 19px 28px;
}
summary {
  list-style: none;
  cursor: pointer;
  display: flex;
  align-items: baseline;
  gap: 17px;
  line-height: 1.5;
  padding: 16px 4px;
  font-weight: 500;
  overflow-wrap: anywhere;
}
summary::-webkit-details-marker {
  display: none;
}
summary::before {
  content: '+';
  font: 16px var(--mono);
  color: var(--gold);
}
details[open] summary::before {
  content: '−';
}
.actions {
  justify-content: space-between;
  flex-direction: row;
}
.empty {
  overflow-wrap: anywhere;
}
</style>

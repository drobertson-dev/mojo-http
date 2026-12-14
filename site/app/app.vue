<script setup>
import {
  ArrowRight,
  Network,
  Wrench,
  Cloud,
  BookOpen,
  Box,
  Braces,
  CodeXml,
  ChevronDown,
  FileCode,
  FolderOpen,
  Globe,
  Layers,
  Menu,
  Search,
  Server,
  X,
} from '@lucide/vue'
import { guides, search, releases, github } from './generated/navigation.json'

const route = useRoute()
const theme = ref('one-dark-pro')
onMounted(() => {
  try {
    if (localStorage.getItem('mojo-http-theme') === 'mojo') theme.value = 'mojo'
  } catch {
    /* Storage can be disabled. */
  }
})
function chooseTheme(event) {
  theme.value = event.target.value
  try {
    localStorage.setItem('mojo-http-theme', theme.value)
  } catch {
    /* The selection still applies in this tab. */
  }
}
useHead(() => ({ htmlAttrs: { 'data-code-theme': theme.value } }))
const menu = ref(false)
const dialog = ref()
const input = ref()
const term = ref('')
const cursor = ref(0)
const home = { path: '/docs', title: 'Overview', group: 'Start here', slug: 'overview' }
const docs = [home, ...guides]
const sections = ['Start here', 'Guides', 'Reference']
const latest = releases.find((r) => r.date)
const top = [
  { title: 'Docs', path: '/docs' },
  { title: 'Playground', path: '/playground' },
  { title: 'Benchmarks', path: '/benchmarks' },
  { title: 'Changelog', path: '/changelog' },
]
const icons = {
  overview: BookOpen,
  'getting-started': Server,
  architecture: Layers,
  api: Braces,
  templates: CodeXml,
  'static-sites': FolderOpen,
  outbound: Globe,
  asgi: Box,
  protocols: Network,
  'app-contract': FileCode,
  deploying: Cloud,
  building: Wrench,
}
const path = computed(() => route.path.replace(/\/$/, '') || '/docs')
const current = computed(() => top.find((p) => path.value.startsWith(p.path))?.path)
const items = [...docs, ...top.slice(1), ...search]
const results = computed(() => {
  const words = term.value.toLowerCase().trim().split(/\s+/)
  return items
    .filter((i) => words.every((w) => (i.title + ' ' + (i.group || '')).toLowerCase().includes(w)))
    .slice(0, 10)
})
function openSearch() {
  menu.value = false
  term.value = ''
  cursor.value = 0
  dialog.value.showModal()
  nextTick(() => input.value.focus())
}
function step(direction) {
  if (!results.value.length) return
  cursor.value = (cursor.value + direction + results.value.length) % results.value.length
  nextTick(() =>
    document.getElementById('match-' + cursor.value)?.scrollIntoView({ block: 'nearest' }),
  )
}
function pick() {
  const result = results.value[cursor.value]
  if (result) {
    dialog.value.close()
    navigateTo(result.path)
  }
}
function keyboard(e) {
  if (e.key === 'Escape') menu.value = false
  if (
    ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') ||
    (e.key === '/' && !dialog.value?.open && !/input|textarea/i.test(e.target.tagName))
  ) {
    e.preventDefault()
    openSearch()
  }
}
watch(
  () => route.fullPath,
  () => {
    menu.value = false
    dialog.value?.close()
  },
)
onMounted(() => window.addEventListener('keydown', keyboard))
onUnmounted(() => window.removeEventListener('keydown', keyboard))
useHead({ titleTemplate: (title) => (title ? title + ' · Mojo HTTP' : 'Mojo HTTP') })
</script>

<template>
  <a href="#main" class="skip">Skip to content</a>
  <header class="top">
    <div class="wrap head">
      <NuxtLink to="/" class="brand" aria-label="Mojo HTTP home"
        ><img width="32" height="30" alt="" src="/mark.svg" /><span
          >Mojo <b>HTTP</b></span
        ></NuxtLink
      >
      <nav class="tabs" aria-label="Site">
        <NuxtLink
          v-for="p in top"
          :key="p.path"
          :class="{ chosen: current === p.path }"
          :to="p.path"
          >{{ p.title }}</NuxtLink
        >
      </nav>
      <button class="search" @click="openSearch" aria-label="Search documentation">
        <Search :size="16" /><span>Search docs</span><kbd>⌘ K</kbd>
      </button>
      <label class="theme" title="Code theme">
        <CodeXml :size="17" />
        <span>{{ theme === 'mojo' ? 'Mojo' : 'One Dark Pro' }}</span>
        <ChevronDown :size="12" />
        <select aria-label="Code theme" :value="theme" @change="chooseTheme">
          <option value="one-dark-pro">One Dark Pro</option>
          <option value="mojo">Mojo</option>
        </select>
      </label>
      <a
        :href="github"
        target="_blank"
        rel="noopener"
        aria-label="GitHub repository"
        class="source"
        title="GitHub"
      >
        <svg viewBox="0 0 24 24" width="21" fill="currentColor" aria-hidden="true">
          <path
            d="M12 .5C5.65.5.5 5.65.5 12c0 5.08 3.29 9.39 7.86 10.91.58.1.79-.25.79-.55v-2.14c-3.2.7-3.88-1.35-3.88-1.35-.52-1.33-1.28-1.68-1.28-1.68-1.05-.72.08-.7.08-.7 1.16.08 1.77 1.19 1.77 1.19 1.03 1.76 2.7 1.25 3.36.95.1-.74.4-1.25.73-1.54-2.55-.29-5.23-1.28-5.23-5.68 0-1.26.45-2.28 1.19-3.09-.12-.29-.52-1.46.11-3.05 0 0 .97-.31 3.16 1.18a10.98 10.98 0 0 1 5.76 0c2.19-1.49 3.15-1.18 3.15-1.18.64 1.59.24 2.76.12 3.05.74.81 1.18 1.83 1.18 3.09 0 4.41-2.69 5.38-5.25 5.67.42.36.78 1.06.78 2.14v3.14c0 .3.21.66.79.55A11.51 11.51 0 0 0 12 .5Z"
          />
        </svg>
      </a>
      <button class="mobile" aria-label="Toggle menu" :aria-expanded="menu" @click="menu = !menu">
        <X v-if="menu" /><Menu v-else />
      </button>
    </div>
  </header>
  <div class="wrap layout" :class="{ wide: current !== '/docs' }">
    <button v-if="menu" class="shade" aria-label="Dismiss menu" @click="menu = false" />
    <aside
      class="side"
      :class="{ open: menu }"
      @click="$event.target.closest('a') && (menu = false)"
    >
      <nav class="mobile-nav" aria-label="Mobile site">
        <NuxtLink v-for="p in top" :key="p.path" :to="p.path">{{ p.title }}</NuxtLink>
      </nav>
      <nav v-for="section in sections" :key="section" :aria-label="section">
        <div class="label">{{ section }}</div>
        <NuxtLink
          v-for="g in docs.filter((g) => g.group === section)"
          :key="g.slug"
          :to="g.path"
          :class="{ selected: path === g.path }"
        >
          <component :is="icons[g.slug]" :size="16" />{{ g.title }}
        </NuxtLink>
      </nav>
      <NuxtLink v-if="latest" :to="latest.path" class="release"
        >v{{ latest.version }} <ArrowRight :size="13" />
      </NuxtLink>
    </aside>
    <main id="main"><NuxtPage /></main>
  </div>
  <dialog ref="dialog" aria-label="Search docs" @click.self="dialog.close()">
    <div class="finder">
      <div class="query">
        <Search :size="20" /><input
          ref="input"
          type="search"
          v-model="term"
          placeholder="Search pages and sections…"
          aria-label="Search pages and sections"
          @input="cursor = 0"
          @keydown.down.prevent="step(1)"
          @keydown.up.prevent="step(-1)"
          @keydown.enter.prevent="pick"
        /><button @click="dialog.close()">Esc</button>
      </div>
      <div class="matches">
        <p v-if="!results.length" role="status">
          No matches. Try “templates”, “static” or “inputs”.
        </p>
        <NuxtLink
          v-for="(item, i) in results"
          :key="item.path"
          :id="'match-' + i"
          :to="item.path"
          :class="{ selected: cursor === i }"
          @mousemove="cursor = i"
          @click="dialog.close()"
        >
          <span>{{ item.title }}</span
          ><small>{{ item.group }}</small>
        </NuxtLink>
      </div>
    </div>
  </dialog>
</template>

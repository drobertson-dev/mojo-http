<script setup>
import { ArrowRight, Check, Copy } from '@lucide/vue'
import { lines, source } from '../generated/ticker.json'

definePageMeta({ alias: ['/docs'] })
useSeoMeta({
  title: 'Overview',
  description: 'See how a Mojo HTTP worker streams a response while serving another connection.',
})
const copied = ref(false)
const phase = ref('send')
const active = computed(() => {
  const text = { send: 'await s.send', wait: 'await sleep_ms', end: 'return 0' }[phase.value]
  return text && lines.find((l) => l.code.includes(text))?.number
})
async function copy() {
  try {
    await navigator.clipboard.writeText(lines.map((l) => l.code).join('\n'))
  } catch {
    const selection = window.getSelection()
    selection.selectAllChildren(document.querySelector('.example pre'))
    return
  }
  copied.value = true
  setTimeout(() => (copied.value = false), 1600)
}
</script>

<template>
  <article class="intro">
    <div class="eyebrow"><span /> Mojo HTTP <i>/</i> Overview</div>
    <h1>Stream a <em>response</em></h1>
    <p class="lead">
      One worker can serve many connections. <code>GET /stream</code> sends a line every 200 ms.
      While it waits, the same worker can answer <code>GET /</code>.
    </p>
    <div class="example">
      <div class="bar">
        <NuxtLink :to="source"
          ><img src="/mark.svg" width="16" height="15" alt="" />examples/hello_server.mojo</NuxtLink
        ><span class="language">Mojo</span>
        <button aria-label="Copy snippet" @click="copy">
          <Check v-if="copied" :size="16" /><Copy v-else :size="16" />
        </button>
      </div>
      <pre><code><span v-for="l in lines" :key="l.number" class="row" :class="{lit: l.number === active}"><span class="line-no">{{l.number}}</span><span v-html="l.html"/></span></code></pre>
    </div>
    <StreamTimeline @phase="phase = $event" />
    <div class="actions">
      <NuxtLink class="cta" to="/docs/getting-started"
        >Build your first server <ArrowRight :size="16"
      /></NuxtLink>
      <NuxtLink to="/docs/architecture"
        >Explore the architecture <ArrowRight :size="15"
      /></NuxtLink>
    </div>
  </article>
</template>

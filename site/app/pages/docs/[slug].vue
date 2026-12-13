<script setup>
import { ArrowRight, ArrowUpRight } from '@lucide/vue'
import { guides, source } from '../../generated/navigation.json'

definePageMeta({ key: (route) => route.path })
const route = useRoute()
const index = guides.findIndex((g) => g.slug === route.params.slug)
if (index === -1) throw createError({ statusCode: 404, statusMessage: 'Page not found' })
const guide = guides[index]
const next = guides[index + 1]
const modules = import.meta.glob('../../generated/*.json')
const { data: article } = await useAsyncData(
  guide.slug,
  async () => (await modules['../../generated/' + guide.slug + '.json']()).default,
)
const active = ref('')
const area = ref()
let headings
useSeoMeta({
  title: guide.title,
  description: article.value.html.replace(/<[^>]*>/g, '').slice(0, 148),
})
function scroll() {
  const best = headings.filter((h) => h.getBoundingClientRect().top <= 132).pop() || headings[0]
  active.value = best?.id
}
onMounted(() => {
  headings = [...area.value.querySelectorAll('h2')]
  scroll()
  window.addEventListener('scroll', scroll, { passive: true })
})
onBeforeUnmount(() => window.removeEventListener('scroll', scroll))
async function act(e) {
  const copy = e.target.closest('button[data-copy]')
  if (copy) {
    try {
      await navigator.clipboard.writeText(
        copy.closest('.snippet').querySelector('code').textContent,
      )
      copy.textContent = 'Copied'
    } catch {
      copy.textContent = 'Select text to copy'
    }
    setTimeout(() => (copy.textContent = 'Copy'), 1900)
  }
  const a = e.target.closest('a')
  if (
    !a ||
    a.origin !== location.origin ||
    e.metaKey ||
    e.ctrlKey ||
    e.altKey ||
    e.shiftKey ||
    e.button !== 0
  )
    return
  e.preventDefault()
  await navigateTo(a.pathname + a.search + a.hash)
}
</script>
<template>
  <div class="reader">
    <article>
      <div class="eyebrow">{{ guide.group }} <i>/</i> {{ guide.title }}</div>
      <h1>{{ article.title }}</h1>
      <div class="prose" ref="area" @click="act" v-html="article.html" />
      <div class="actions">
        <NuxtLink v-if="next" :to="next.path"
          >Next · {{ next.title }} <ArrowRight :size="16"
        /></NuxtLink>
        <a :href="source + guide.file">View Markdown <ArrowUpRight :size="16" /></a>
      </div>
    </article>
    <nav class="toc" aria-label="On this page">
      <div class="label">On this page</div>
      <a
        v-for="item in article.contents"
        :key="item.id"
        :class="{ here: active === item.id }"
        :href="'#' + item.id"
        >{{ item.label }}</a
      >
    </nav>
  </div>
</template>

<script setup>
import { ArrowRight, ArrowUp, ChevronDown } from '@lucide/vue'
import { guides } from '../../generated/navigation.json'

definePageMeta({ key: (route) => route.path })
const route = useRoute()
const index = guides.findIndex((g) => g.slug === route.params.slug)
if (index === -1) throw createError({ statusCode: 404, statusMessage: 'Page not found' })
const guide = guides[index]
const isSource = guide.group === 'Source'
const next = ['Source', 'Further reading'].includes(guide.group) ? null : guides[index + 1]
const { data: article } = await readPage(guide.slug)
const toc = ref()
const active = ref('')
const area = ref()
let headings
useSeoMeta({
  title: guide.title,
  description: isSource
    ? 'Read ' + guide.file + ' in the Mojo HTTP source.'
    : article.value.blocks[0].body.replace(/<[^>]*>/g, '').slice(0, 148),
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
</script>
<template>
  <div class="reader" :class="{ file: !article.contents.length, 'source-page': isSource }">
    <article>
      <div class="eyebrow">
        {{ guide.group }} <i>/</i> {{ isSource ? 'Mojo HTTP' : guide.title }}
      </div>
      <h1>{{ article.title }}</h1>
      <details v-if="article.contents.length" ref="toc" class="jump">
        <summary>On this page <ChevronDown :size="16" /></summary>
        <a
          v-for="item in article.contents"
          :key="item.id"
          :href="'#' + item.id"
          @click="toc.open = false"
          >{{ item.label }}</a
        >
      </details>
      <div ref="area" @click="contentClick">
        <template v-for="(block, i) in article.blocks" :key="i">
          <div class="prose" :class="{ opening: i === 0 }" v-html="block.body" />
          <GuideVisual v-if="block.figure" :figure="block.figure" />
        </template>
      </div>
      <div class="actions">
        <NuxtLink v-if="next && next.group !== 'Further reading'" :to="next.path"
          >Next · {{ next.title }} <ArrowRight :size="16"
        /></NuxtLink>
        <a href="#main">Back to top <ArrowUp :size="15" /></a>
      </div>
    </article>
    <nav v-if="article.contents.length" class="toc" aria-label="On this page">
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

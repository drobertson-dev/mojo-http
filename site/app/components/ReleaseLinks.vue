<script setup>
import { ArrowRight, BookOpen, GitCompare, ArrowUpRight } from '@lucide/vue'
defineProps({ entry: { type: Object, required: true }, full: Boolean })
</script>
<template>
  <div class="release-links">
    <NuxtLink v-if="!full" :to="entry.path" :aria-label="'Release notes for ' + entry.label"
      >Release notes <ArrowRight :size="14"
    /></NuxtLink>
    <NuxtLink v-if="entry.guide" :to="entry.guide[1]"
      ><BookOpen :size="15" />{{ entry.guide[0] }}</NuxtLink
    >
    <a
      v-if="entry.compare"
      :href="entry.compare"
      target="_blank"
      rel="noopener"
      title="Compare changes on GitHub"
      ><GitCompare :size="15" />Compare changes <ArrowUpRight :size="13"
    /></a>
  </div>
</template>
<style scoped>
.release-links {
  display: flex;
  align-items: center;
  gap: 12px 24px;
  flex-wrap: wrap;
}
a {
  display: inline-flex;
  align-items: center;
  gap: 7px;
  font-size: 13px;
  color: var(--sub);
  font-weight: 450;
}
a:first-child,
a:hover {
  color: var(--gold);
}
a:last-child:hover {
  color: var(--ink);
}
@media (max-width: 550px) {
  .release-links {
    gap: 12px 18px;
  }
}
</style>

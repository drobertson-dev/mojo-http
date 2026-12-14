<script setup>
defineProps({ error: Object })
</script>
<template>
  <main class="report">
    <h1>{{ error.statusCode === 404 ? 'Page not found' : 'Unable to load this page' }}</h1>
    <a class="cta" href="/docs">Return to the docs</a>
  </main>
</template>

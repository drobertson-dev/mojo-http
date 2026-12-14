<script setup>
const { rows } = defineProps({ rows: { type: Array, required: true }, highlight: String })
const max = computed(() => Math.max(...rows.map((r) => r.value)))
</script>
<template>
  <div class="measurements">
    <div
      class="reading"
      v-for="row in rows"
      :class="{ accent: !highlight || highlight === row.label }"
      :key="row.label"
    >
      <span>{{ row.label }}</span>
      <div aria-hidden="true"><span :style="{ width: (row.value / max) * 100 + '%' }" /></div>
      <b>{{ row.display }}</b>
    </div>
  </div>
</template>
<style scoped>
.measurements {
  display: grid;
  grid-template-columns: auto 1fr auto;
  gap: 9px 14px;
  font: 12px/1.6 var(--mono);
  color: var(--sub);
}
.reading {
  grid-column: 1/-1;
  display: grid;
  grid-template-columns: subgrid;
  align-items: center;
}
.reading div {
  background: #242424;
  border-radius: 3px;
}
.reading div span {
  display: block;
  height: 12px;
  border-radius: 3px;
  background: repeating-linear-gradient(-50deg, #626262 0 2px, #414141 2px 5px);
  border: 1px solid #6a6a6a;
}
.reading b {
  font-weight: 480;
  text-align: right;
}
.accent {
  color: var(--gold);
}
.accent div span {
  background: linear-gradient(90deg, #b08b48, #f2d18e);
  border: 0;
}
@media (max-width: 550px) {
  .measurements {
    font-size: 11px;
    column-gap: 10px;
  }
}
</style>

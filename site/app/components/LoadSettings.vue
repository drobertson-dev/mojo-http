<script setup>
import { data, handlerNames } from '../utils/measurements'
const workload = defineModel('workload', { required: true })
const connections = defineModel('connections', { required: true })
</script>
<template>
  <div class="bench-toolbar">
    <div class="switch" role="group" aria-label="Workload">
      <button
        v-for="(label, key) in handlerNames"
        :key="key"
        :aria-pressed="key === workload"
        @click="workload = key"
      >
        {{ label }}
      </button>
    </div>
    <label class="count">
      Connections
      <select v-model="connections">
        <option v-for="n of data.connections" :key="n" :value="n">{{ n }}</option>
      </select>
    </label>
    <slot />
  </div>
</template>
<style scoped>
.count {
  display: flex;
  gap: 12px;
  align-items: center;
  font-size: 13px;
  color: var(--sub);
}
select {
  padding: 7px 10px;
  background: #222;
  border: 1px solid #404040;
  color: var(--ink);
  font: 13px var(--mono);
  border-radius: 6px;
}
</style>

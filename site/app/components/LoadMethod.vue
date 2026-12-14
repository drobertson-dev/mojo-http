<script setup>
import { data } from '../utils/measurements'
</script>
<template>
  <details class="bench-how">
    <summary>How we measured this</summary>
    <p>
      {{ data.date }} · Build <code>{{ data.build }}</code> · {{ data.model }} · Linux ·
      {{ data.quota ? data.quota + ' vCPUs' : 'No CPU quota' }} ·
      {{ data.ramGiB ? data.ramGiB + ' GiB limit' : 'No RAM limit' }}.
    </p>
    <p>
      One Mojo HTTP worker served HTTP/1.1 over loopback using epoll. The Go client shared the host.
      Each connection sent one request at a time. After a one-second warmup we increased the offered
      rate in {{ data.seconds }}-second steps, with a fresh server for each combination of handler
      and connection count.
    </p>
    <p>
      Throughput counts completed requests per second. The p99 includes queueing from the scheduled
      send time until the client received the full response. CPU includes the server process only,
      relative to one core. RSS is the highest resident memory sample taken every 50 ms. It excludes
      kernel socket memory.
    </p>
    <p>
      These short runs use small responses and persistent connections. They do not establish a safe
      memory limit for TLS, slow clients, large bodies or other workloads.
    </p>
  </details>
</template>

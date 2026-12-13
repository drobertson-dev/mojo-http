<script setup>
import { ArrowUpRight } from '@lucide/vue'
import { releases, github } from '../generated/navigation.json'
useSeoMeta({ title: 'Changelog', description: 'Release notes, fixes and changes to Mojo HTTP.' })
const notes = {
  '0.0.7': [
    'TLS and connection efficiency',
    'Fixes a TLS connection close after file responses. Idle connections use less memory, template rendering takes less work and large responses need fewer writes.',
  ],
  '0.0.6': [
    'Security fixes and compiler repairs',
    'Includes fixes from the project review and 30 compiler and standard library patches. Hash values can now differ between processes.',
  ],
  '0.0.5': [
    'Static files and HttpArena',
    'Updates static file handling, the PostgreSQL client defaults and the rate limiter. Adds Host validation and the submitted HttpArena entries.',
  ],
  '0.0.4': [
    'Middleware and the project toolchain',
    'Adds signed sessions, rate limits and middleware. This is the first release built with the project’s patched Mojo compiler.',
  ],
  '0.0.3': [
    'Runtime and listener fixes',
    'Improves shutdown for unfinished tasks and fixes a race between servers sharing a Unix socket path.',
  ],
  '0.0.2': [
    'First maintenance release',
    'Addresses nine findings from review of the initial release, each covered by a regression test.',
  ],
  '0.0.1': [
    'Initial release',
    'Introduces the native runtime, HTTP server, clients and application framework.',
  ],
}
function dateLabel(date) {
  return new Date(date).toLocaleDateString('en-GB', {
    day: 'numeric',
    month: 'short',
    year: 'numeric',
    timeZone: 'UTC',
  })
}
</script>
<template>
  <article class="report">
    <div class="eyebrow"><span /> Mojo HTTP <i>/</i> Releases</div>
    <h1>Change<em>log</em></h1>
    <p class="lead">
      Highlights from each release. Read the
      <a :href="github + '/blob/main/CHANGELOG.md#unreleased'">unreleased changes</a> for work on
      the main branch.
    </p>
    <div class="versions">
      <section v-for="r in releases" :key="r.version">
        <div>
          <strong>v{{ r.version }}</strong
          ><time :datetime="r.date">{{ dateLabel(r.date) }}</time>
        </div>
        <div>
          <h2>{{ notes[r.version]?.[0] || 'Release ' + r.version }}</h2>
          <p v-if="notes[r.version]">{{ notes[r.version][1] }}</p>
          <a
            :href="
              github + '/blob/main/CHANGELOG.md#' + r.version.replaceAll('.', '') + '-' + r.date
            "
            >Release notes <ArrowUpRight :size="15"
          /></a>
        </div>
      </section>
    </div>
  </article>
</template>

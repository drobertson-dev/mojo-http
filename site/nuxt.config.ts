import { generateGuides } from './scripts/guides.mjs'

const pages = generateGuides()

export default defineNuxtConfig({
  compatibilityDate: '2026-01-01',
  devtools: { enabled: false },
  telemetry: false,
  css: ['~/assets/site.css'],
  sourcemap: false,
  runtimeConfig: { public: { livePlayground: process.env.MOJO_HTTP_PLAYGROUND === '1' } },
  app: {
    head: {
      htmlAttrs: { lang: 'en' },
      link: [{ rel: 'icon', href: '/mark.svg', type: 'image/svg+xml' }],
      meta: [{ name: 'theme-color', content: '#0b0b0b' }],
    },
  },
  nitro: {
    prerender: {
      routes: ['/', '/docs', '/playground', '/benchmarks', '/changelog', ...pages],
      crawlLinks: true,
      failOnError: true,
    },
  },
})

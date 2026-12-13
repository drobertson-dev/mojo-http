import { generateGuides } from './scripts/guides.mjs'

const pages = generateGuides()

export default defineNuxtConfig({
  compatibilityDate: '2026-01-01',
  devtools: { enabled: false },
  telemetry: false,
  css: ['~/assets/site.css'],
  sourcemap: false,
  app: {
    head: {
      htmlAttrs: { lang: 'en' },
      link: [{ rel: 'icon', href: '/mark.svg', type: 'image/svg+xml' }],
      meta: [{ name: 'theme-color', content: '#111210' }],
    },
  },
  nitro: {
    prerender: {
      routes: ['/', '/docs', '/benchmarks', '/changelog', ...pages],
      crawlLinks: true,
      failOnError: true,
    },
  },
})

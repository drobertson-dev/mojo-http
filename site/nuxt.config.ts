import { generateGuides } from './scripts/guides.mjs'

const pages = generateGuides()
const origins = (process.env.MOJO_HTTP_RACE_ORIGINS || '')
  .split(',')
  .map((address) => address.trim())
  .filter(Boolean)
if (
  origins.length &&
  (origins.length !== 3 ||
    new Set(origins).size !== 3 ||
    origins.some((value) => {
      const url = new URL(value)
      return url.protocol !== 'https:' || url.origin !== value
    }))
) {
  throw new Error('MOJO_HTTP_RACE_ORIGINS requires three distinct HTTPS origins without paths')
}

export default defineNuxtConfig({
  compatibilityDate: '2026-01-01',
  devtools: { enabled: false },
  telemetry: false,
  css: ['~/assets/site.css'],
  sourcemap: false,
  runtimeConfig: {
    public: { livePlayground: process.env.MOJO_HTTP_PLAYGROUND === '1', raceOrigins: origins },
  },
  app: {
    head: {
      htmlAttrs: { lang: 'en' },
      link: [{ rel: 'icon', href: '/mark.svg', type: 'image/svg+xml' }],
      meta: [{ name: 'theme-color', content: '#0b0b0b' }],
    },
  },
  nitro: {
    prerender: {
      routes: [
        '/',
        '/docs',
        '/playground',
        '/benchmarks',
        '/benchmarks/race',
        '/benchmarks/replay',
        '/benchmarks/capacity',
        '/changelog',
        ...pages,
      ],
      crawlLinks: true,
      failOnError: true,
    },
  },
})

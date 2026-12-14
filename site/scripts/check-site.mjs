// Run against the actual deployment output, including links in rendered Markdown.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { containerBudget } from '../app/utils/memory.js'
import { examples } from '../app/utils/playground.js'
import { protocols, tiles } from '../app/utils/race.js'
import { data, capacity, observed } from '../app/utils/measurements.js'

const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8')
const { guides, search, releases, github } = JSON.parse(read('../app/generated/navigation.json'))
const origin = 'https://docs.invalid'
const routes = [
  '/',
  '/docs',
  '/playground',
  '/benchmarks',
  '/benchmarks/race',
  '/benchmarks/replay',
  '/benchmarks/capacity',
  '/changelog',
  ...guides.map((g) => g.path),
  ...releases.map((r) => r.path),
]
const documents = new Map()
for (const route of routes) {
  const page = read('../.output/public' + (route === '/' ? '' : route) + '/index.html')
  assert.equal(page.match(/<h1\b/g)?.length, 1, 'Check page heading at ' + route)
  const ids = new Set([...page.matchAll(/\sid="([^"]+)"/g)].map((m) => m[1]))
  const links = [...page.matchAll(/<a\b[^>]*?\shref="([^"]*)"/g)].map((m) => m[1])
  documents.set(route, { ids, links })
}
assert.equal(documents.size, routes.length, 'Duplicate route')
function checkLink(route, href) {
  assert.ok(
    href && !href.startsWith(github + '/blob/') && !href.startsWith(github + '/tree/'),
    route + ' must use an in-app reference for ' + href,
  )
  const url = new URL(href, origin + route)
  if (url.origin !== origin) return
  const dest = documents.get(url.pathname.replace(/\/$/, '') || '/')
  const fragment = decodeURIComponent(url.hash.slice(1))
  assert.ok(dest && (!fragment || dest.ids.has(fragment)), route + ' has a broken link to ' + href)
}
for (const [route, page] of documents) {
  for (const href of page.links) checkLink(route, href)
}
for (const entry of search) checkLink('Search', entry.path)
// Keep the interactive memory diagram consistent with tests/platform/test_memory.mojo.
for (const [limit, held, threshold] of [
  [4096, 0, 3072],
  [4096, 3200, 3840],
  [768, 0, 512],
  [512, 300, 406],
  [512, 512, 512],
]) {
  assert.deepEqual(containerBudget(limit, held), {
    threshold,
    reserve: limit - threshold,
    room: threshold - held,
  })
}
// The benchmark cards summarise the local runs in the protocol guide.
const report = read('../../docs/PROTOCOLS.md').split('## HttpArena checks')[1].split('\n## ')[0]
const suites = [...report.matchAll(/\| (\d+) \/ (\d+) \|/g)]
const entry = JSON.parse(read('../../bench/httparena/meta.json'))
assert.equal(suites.length, entry.spec.length, 'Check the list of conformance suites')
const totals = [1, 2].map((i) => suites.reduce((sum, row) => sum + Number(row[i]), 0))
const results = read('../.output/public/benchmarks/index.html').replace(/<[^>]+>/g, '')
assert.ok(results.includes(totals.join(' / ')), 'Check conformance totals')
const [, passed, run] = report.match(/(\d+) of (\d+) workloads run/)
assert.ok(entry.resilience && results.includes(passed + ' / ' + run), 'Check resilience totals')

// Only the first example is rendered until the browser reads the query string.
const { cards, path: source } = JSON.parse(read('../app/generated/playground.json'))
const tabs = documents.get('/playground').links
assert.deepEqual(
  cards.map((card) => card.id),
  Object.keys(examples),
)
assert.ok(tabs.includes(source), 'Missing playground source link')
for (const { id, code } of cards) {
  assert.ok(tabs.includes('/playground?example=' + id), 'Missing playground tab for ' + id)
  assert.ok(code.includes('def ' + id + '('), 'Check the extracted source for ' + id)
  checkLink('/playground', examples[id].docs[1])
}
// Check the published samples against a running local server on request.
// A normal static build needs neither Mojo nor an open port.
if (process.argv[2] === '--live') {
  const port = Number(process.argv[3] ?? 8080)
  assert.ok(Number.isInteger(port) && port > 0 && port <= 65535, 'Invalid preview port')
  for (const { url, sample } of Object.values(examples)) {
    const res = await fetch('http://127.0.0.1:' + port + url, {
      redirect: 'error',
      signal: AbortSignal.timeout(5000),
    })
    assert.equal(res.status, 200, url)
    assert.match(res.headers.get('server-timing') || '', /prepare;dur=[0-9]/, url)
    assert.equal(res.headers.get('x-mojo-protocol'), 'HTTP/1.1', url)
    assert.equal((await res.text()).trimEnd(), sample, url)
  }
  console.log('All playground samples match the local Mojo HTTP responses.')
}
// A replay must contain every tile exactly once, in arrival order.
const race = JSON.parse(read('../app/race.json'))
assert.deepEqual(
  race.lanes.map((lane) => lane.protocol),
  protocols,
)
for (const { arrivals } of race.lanes) {
  assert.equal(arrivals.length, tiles)
  assert.deepEqual(
    new Set(arrivals.map(([key]) => key)),
    new Set(Array.from({ length: tiles }, (_, i) => i)),
  )
  for (const [i, [, ms]] of arrivals.entries())
    assert.ok(Number.isFinite(ms) && ms >= (arrivals[i - 1]?.[1] || 0))
}
for (const [handler, runs] of Object.entries(data.runs)) {
  assert.equal(data.paths[handler], examples[handler].url)
  for (const count of data.connections) {
    const rows = runs[count]
    assert.ok(rows.length > 1)
    for (const [index, row] of rows.entries()) {
      for (const key of ['offered', 'rps', 'p99', 'cpuUs', 'cpu', 'rssKiB'])
        assert.ok(Number.isFinite(row[key]) && row[key] > 0, key)
      assert.ok(row.offered > (rows[index - 1]?.offered || 0))
      const estimate = capacity(rows, row.offered, 30)
      assert.equal(estimate.sample, row)
      assert.equal(Boolean(estimate.error), !observed(row))
    }
    assert.ok(capacity(rows, 0, 30).error)
    assert.ok(capacity(rows, rows.at(-1).offered + 1, 30).error)
  }
}
// A synthetic input checks the arithmetic independently of the captured runs.
const known = [{ offered: 10000, rps: 10000, cpuUs: 80 }]
assert.equal(capacity(known, 5000, 30).demand, 40)
assert.equal(capacity(known, 10000, 30).fits, false)
assert.equal(capacity(known, 10000, 10).fits, true)

for (const release of releases) {
  if (!release.headline) continue
  assert.ok(release.points.length, 'Missing changelog highlights for ' + release.version)
  const notes = JSON.parse(read('../app/generated/release-' + release.version + '.json'))
  assert.equal(release.points[0], notes.changes[0].title)
}
const listed = documents.get('/changelog').links
for (const { path } of releases)
  assert.ok(listed.includes(path), 'Missing release link for ' + path)
assert.equal(
  releases.length,
  read('../../CHANGELOG.md').match(/^## /gm)?.length,
  'Check release headings',
)
console.log(
  'Checked ' +
    documents.size +
    ' pages, ' +
    search.length +
    ' search results and ' +
    releases.length +
    ' changelog entries.',
)

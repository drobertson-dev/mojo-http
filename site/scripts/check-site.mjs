// Run against the actual deployment output, including links in rendered Markdown.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'

const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8')
const { guides, search, releases, github } = JSON.parse(read('../app/generated/navigation.json'))
const origin = 'https://docs.invalid'
const routes = [
  '/',
  '/docs',
  '/benchmarks',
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

// Only the named Markdown pages and their selected examples enter the static build.
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { fileURLToPath } from 'node:url'
import { join, posix } from 'node:path'
import MarkdownIt from 'markdown-it'
import GithubSlugger from 'github-slugger'
import hljs from 'highlight.js/lib/core'
import python from 'highlight.js/lib/languages/python'
import shell from 'highlight.js/lib/languages/bash'
import json from 'highlight.js/lib/languages/json'
import ini from 'highlight.js/lib/languages/ini'
import xml from 'highlight.js/lib/languages/xml'

const root = fileURLToPath(new URL('../../', import.meta.url))
const output = join(root, 'site/app/generated')
const read = (file) => readFileSync(join(root, file), 'utf8')
const save = (key, data) => writeFileSync(join(output, key + '.json'), JSON.stringify(data))
const github = 'https://github.com/drobertson-dev/mojo-http'
const guides = [
  ['getting-started', 'GETTING-STARTED', 'Your first server', 'Start here'],
  ['architecture', 'ARCHITECTURE', 'Architecture', 'Start here'],
  ['api', 'API', 'Typed JSON APIs', 'Guides'],
  ['templates', 'TEMPLATES', 'HTML templates', 'Guides'],
  ['static-sites', 'STATIC-SITES', 'Static sites', 'Guides'],
  ['outbound', 'OUTBOUND', 'Outbound HTTP', 'Guides'],
  ['asgi', 'ASGI', 'Python ASGI', 'Guides'],
  ['protocols', 'PROTOCOLS', 'Protocols', 'Reference'],
  ['app-contract', 'APP-CONTRACT', 'App contract', 'Reference'],
  ['deploying', 'DEPLOYING', 'Deployment', 'Reference'],
  ['building', 'BUILDING', 'Build and test', 'Reference'],
  ['asgi-package', 'python/README.md', 'ASGI package'],
  ['asgi-checks', 'tests/asgi/README.md', 'ASGI checks'],
  ['security', 'SECURITY.md', 'Security'],
  ['forms', 'examples/forms/README.md', 'Forms example'],
  ['measurements', 'bench/README.md', 'Development benchmarks'],
  ['toolchain', 'toolchain/README.md', 'Compiler toolchain'],
  ['async', 'ASYNC-ENVELOPE', 'Async lifetimes'],
  ['testing', 'tests/fuzz/README.md', 'Test harnesses'],
  [
    'float-report',
    'docs/upstream-reports/06-float-written-reads-back-as-another-double/README.md',
    'Float conversion report',
  ],
].map(([slug, file, title, group = 'Further reading']) => ({
  slug,
  file: file.endsWith('.md') ? file : 'docs/' + file + '.md',
  title,
  group,
  path: '/docs/' + slug,
}))

// Files opened from guides have their own URLs. Never walk the checkout or
// publish arbitrary paths obtained from Markdown.
const files = [
  'examples/hello_server.mojo',
  'examples/docs_playground.mojo',
  'examples/docs_race.mojo',
  'examples/api_server.mojo',
  'examples/portable_api.mojo',
  'examples/echo_server.mojo',
  'examples/outbound_app.mojo',
  'examples/portable_app.mojo',
  'examples/static_site.mojo',
  'bench/httparena/fortunes.html',
  'tests/api/fastapi_app.py',
  'tests/asgi/middleware_app.py',
  'tests/api/cors_server.mojo',
  'tests/http/test_middleware.mojo',
  'tests/testing/test_api_with_test_client.mojo',
  'tests/regex/check.py',
  'tests/api/api_check.py',
  'scripts/api-check.sh',
  'mojo_http/regex/engine.mojo',
  'mojo_http/api/security.mojo',
  'mojo_http/h3/server.mojo',
  'mojo_http/http/compress.mojo',
  'mojo_http/quic/conn.mojo',
  'mojo_http/tls/client.mojo',
  'mojo_http/tls/x509.mojo',
  'tests/client/outbound_check.py',
  'tests/client/client_driver.mojo',
  'tests/client/borrow_driver.mojo',
  'tests/client/openssl_server.c',
  'tests/ws/ws_client.mojo',
  'recipe/recipe.yaml',
  '.github/workflows/release.yml',
  'Dockerfile',
  'examples/forms/api.mojo',
  'examples/forms/gateway.mojo',
  'examples/forms/summarizer.mojo',
  'examples/forms/forms.proto',
  'examples/forms/forms_pb.mojo',
]
for (const file of files) {
  const slug = 'source-' + file.replace(/^\./, '').replace(/[._/]/g, '-').toLowerCase()
  guides.push({ slug, file, title: file, group: 'Source', path: '/docs/' + slug })
}

for (const [lang, grammar] of Object.entries({ python, sh: shell, json, toml: ini, html: xml }))
  hljs.registerLanguage(lang, grammar)
hljs.registerLanguage('mojo', (h) => ({
  keywords: {
    keyword:
      'import from as def fn struct async await for in if not elif else while ref mut out var comptime raises try except return break continue pass trait alias staticmethod and or raise print inout owned where constrained del assert is',
    literal: 'True False None',
    type: 'Int Float64 Bool String StringSpan List Optional Self Request Response Router Stream',
  },
  contains: [
    h.HASH_COMMENT_MODE,
    { scope: 'string', begin: /"{3}/, end: /"{3}/ },
    h.QUOTE_STRING_MODE,
    h.APOS_STRING_MODE,
    h.NUMBER_MODE,
    { scope: 'meta', begin: /@\w+/ },
    { scope: 'type', begin: /\b[A-Z]\w*/ },
    { scope: 'title', begin: /\b(?!print\b)\w+(?=\()/ },
    { scope: 'operator', begin: /[+*/%<>=!&|^-]+/ },
  ],
}))
const md = new MarkdownIt({ html: false, linkify: false })
const esc = md.utils.escapeHtml
const tokenText = (children) =>
  children
    .map((t) => (t.type === 'softbreak' || t.type === 'hardbreak' ? ' ' : t.content))
    .join('')
    .trim()

function highlight(code, lang) {
  return lang && hljs.getLanguage(lang) ? hljs.highlight(code, { language: lang }).value : esc(code)
}
function fence(tokens, i) {
  const { content, info } = tokens[i]
  const lang = info.trim().split(/\s+/)[0]
  const name =
    {
      sh: 'Terminal',
      bash: 'Terminal',
      mojo: 'Mojo',
      python: 'Python',
      toml: 'TOML',
      json: 'JSON',
      html: 'HTML',
    }[lang] ||
    lang ||
    'Text'
  return (
    '<div class="snippet"><div class="bar"><span>' +
    esc(name) +
    '</span><button type="button" data-copy aria-label="Copy code">Copy</button></div><pre><code>' +
    highlight(content.trimEnd(), lang) +
    '</code></pre></div>'
  )
}
md.renderer.rules.fence = fence
md.renderer.rules.code_block = fence
function resolveLink(origin, href) {
  if (href === github) return '/docs'
  const main = github + '/blob/main/'
  if (href?.startsWith(main)) return resolveLink('', href.slice(main.length))
  if (!href || /^(?:[a-z]+:|#|\/)/i.test(href)) return href
  const [rel, fragment] = href.split('#')
  const file = posix.normalize(posix.join(posix.dirname(origin), rel))
  if (file === 'CHANGELOG.md') return '/changelog' + (fragment ? '/' + fragment : '')
  const guide = guides.find((g) => g.file === file)
  if (!guide) {
    // Ancillary reports also cite files outside the published selection. Keep the citation
    // text without creating a dead link or exporting the entire directory.
    if (guides.some((g) => g.file === origin && g.group === 'Further reading')) return null
    throw new Error('Add a local destination for ' + file + ' from ' + origin)
  }
  return guide.path + (fragment ? '#' + fragment : '')
}

function linkTokens(nodes, file) {
  for (let i = 0; i < nodes.length; i++) {
    const node = nodes[i]
    if (node.type !== 'link_open') continue
    const url = resolveLink(file, node.attrGet('href'))
    if (url) {
      node.attrSet('href', url)
      if (/^https?:/.test(url)) {
        node.attrSet('target', '_blank')
        node.attrSet('rel', 'noopener')
      }
    } else {
      nodes.splice(
        nodes.findIndex((n, j) => j > i && n.type === 'link_close'),
        1,
      )
      nodes.splice(i, 1)
    }
  }
}
const html = (tokens) => md.renderer.render(tokens, md.options, {})

// Keep historical development measurements separate from the official run.
// Each selected section retains its original heading and anchor.
function guideText(g) {
  const text = read(g.file)
  if (g.slug !== 'measurements') return text
  const sections = text.split(/(?=^## )/m)
  const selected = sections.filter((s) =>
    /^## (The ASGI bridge|WebSockets in the bridge|Workers pinned|The fixed-rate profiles|0\.0\.5 against 0\.0\.6|What a held connection keeps|HTTP\/3: what the client pays|JSON on Mojo 1\.3|POST JSON on four|HTTP\/2 on four|Uneven load on eight|Every scored load)/.test(
      s,
    ),
  )
  return (
    '# Development benchmarks\n\nSelected measurements from development machines. For the official results, see [HttpArena](/benchmarks).\n\n' +
    sections[0].slice(sections[0].indexOf('\n')) +
    selected.join('')
  )
}

// A diagram goes between top-level blocks, so copied examples, Markdown
// anchors and server-rendered content still work without client scripting.
const illustrations = {
  'getting-started': { 'define-the-routes': 'routes' },
  architecture: {
    'follow-a-request': 'request',
    layering: 'layers',
    'the-runtime': 'executor',
    'what-a-connection-holds': 'buffers',
    'serving-a-connection': 'pressure',
  },
  asgi: { workers: 'workers', performance: 'inline' },
  api: { 'side-by-side': 'validation', middleware: 'hooks' },
  protocols: { 'http11-rfc-9112': 'transport', 'websockets-rfc-6455': 'sockets' },
  'app-contract': { '1-portable-surface': 'contract' },
  'static-sites': { 'check-a-direct-link': 'files' },
  outbound: { 'make-a-request': 'reuse', 'how-a-call-goes': 'outgoing' },
  templates: { 'checked-when-loaded': 'template' },
  deploying: { settings: 'proxy', memory: 'memory' },
  building: { building: 'build' },
}
// Expose common API and setting names even when a heading uses plain language.
const topics = {
  api: {
    dictionaries: 'Dictionaries · Dict and Map',
    'json-without-a-fixed-schema': 'JsonDocument · JSON without a fixed schema',
  },
  'app-contract': {
    '4-requests': 'Request.host() · Effective host and port',
    'routing-in-mojo-http': 'Router · OPTIONS, 404, 405 and 501',
  },
  deploying: {
    'http2-only-listeners': 'h1 and h2 · HTTP/2-only listeners',
    memory: 'memory_budget · Memory limits and ServerStats.shed',
  },
  protocols: {
    'protocol-conformance': 'HttpArena · Protocol conformance results',
    resilience: 'HttpArena · Resilience results',
  },
  'static-sites': { 'cloudflare-pages': 'Publish the docs on Cloudflare Pages' },
}

function render(g, search) {
  if (g.group === 'Source') {
    const ext = posix.extname(g.file).slice(1)
    const language = { py: 'python', yml: 'yaml' }[ext] || ext
    const code = read(g.file)
      .replaceAll('__async def', 'async def')
      .replaceAll('__await ', 'await ')
    save(g.slug, {
      title: g.title,
      contents: [],
      blocks: [{ body: fence([{ content: code, info: language }], 0) }],
    })
    return
  }
  const tokens = md.parse(guideText(g), {})
  const slugger = new GithubSlugger()
  const contents = []
  const title = g.slug === 'async' ? 'Async lifetimes and compiler history' : tokens[1].content
  const figures = illustrations[g.slug] || {}
  const blocks = []
  let start = 3,
    section
  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i]
    if (token.type === 'heading_open') {
      const label = tokenText(tokens[i + 1].children)
      const id = slugger.slug(label)
      token.attrSet('id', id)
      if (token.tag === 'h2') {
        section = id
        contents.push({ label, id })
        search.push({ title: label, group: g.title, path: g.path + '#' + id })
      }
      const topic = topics[g.slug]?.[id]
      if (topic) search.push({ title: topic, group: g.title, path: g.path + '#' + id })
      const figure = figures[id]
      if (figure) {
        // Keep a section’s diagram visible when following its heading link.
        // These three figures summarise the material above the heading.
        const above = ['transport', 'template', 'reuse'].includes(figure)
        const boundary = above ? i : i + 3
        blocks.push({ body: html(tokens.slice(start, boundary)), figure })
        start = boundary
      }
    }
    if (g.slug === 'asgi' && section === 'the-launcher') {
      if (token.type === 'bullet_list_open') token.attrSet('class', 'flags')
      if (token.type === 'list_item_open') {
        const nodes = tokens[i + 2]?.children || []
        const label = nodes
          .slice(
            0,
            nodes.findIndex((t) => t.type === 'strong_close'),
          )
          .filter((t) => t.type === 'code_inline')
          .map((t) => t.content)
          .join(' ')
        if (label.startsWith('--')) {
          const id = 'flag-' + label.slice(2).split(' ')[0]
          token.attrSet('id', id)
          search.push({ title: label, group: 'ASGI launcher', path: g.path + '#' + id })
        }
      }
    }
    if (token.children) linkTokens(token.children, g.file)
  }
  if (blocks.length !== Object.keys(figures).length)
    throw new Error('Check diagram headings in ' + g.file)
  blocks.push({ body: html(tokens.slice(start)) })
  save(g.slug, { title, contents, blocks })
}

// The first release has a list per subsystem. Later releases use a bold
// lead on each change. Keep any unrecognised layout intact as plain Markdown.
function releaseSections(tokens, version) {
  const original = { intro: html(tokens), changes: [] }
  const changes = []
  const groups = version === '0.0.1'
  const starts = []
  for (const [i, t] of tokens.entries()) {
    if (
      groups
        ? t.type === 'paragraph_open' && t.level === 0 && tokens[i + 1].content.startsWith('**')
        : t.type === 'list_item_open' && t.level === 1
    )
      starts.push(i)
  }
  if (!starts.length) return original
  if (
    !groups &&
    (tokens[starts[0] - 1].type !== 'bullet_list_open' ||
      tokens.at(-1).type !== 'bullet_list_close' ||
      tokens.filter((t) => t.level === 0 && t.type === 'bullet_list_open').length !== 1)
  )
    return original
  const intro = html(tokens.slice(0, starts[0] - (groups ? 0 : 1)))
  for (const [index, i] of starts.entries()) {
    const first = tokens[i + (groups ? 1 : 2)]
    const close = first.children?.findIndex((t) => t.type === 'strong_close')
    if (!close || close < 1 || !first.content.startsWith('**')) return original
    const title = tokenText(first.children.slice(0, close))
    const end = starts[index + 1] ?? (groups ? tokens.length : tokens.length - 1)
    const body = tokens.slice(i + (groups ? 0 : 1), end - (groups ? 0 : 1))
    // Keep sentence fragments attached to the words that follow them.
    if (groups || title.endsWith('.')) {
      const rest = first.children.slice(close + 1)
      const head = body.indexOf(first)
      body[head] = { ...first, children: rest }
      if (!rest.some((t) => t.content?.trim())) body.splice(head - 1, 3)
    }
    changes.push({ title, html: html(body) })
  }
  return { intro, changes }
}

function releaseNotes(search) {
  const text = read('CHANGELOG.md')
  const headings = [...text.matchAll(/^## (Unreleased|(\d+\.\d+\.\d+) \(([\d-]+)\))$/gm)]
  return headings.map((match, i) => {
    const version = match[2] || 'unreleased'
    const date = match[3]
    const path = '/changelog/' + version
    const body = text.slice(match.index + match[0].length, headings[i + 1]?.index)
    const tokens = md.parse(
      body.replaceAll('__async def', 'async def').replaceAll('__await ', 'await '),
      {},
    )
    for (const token of tokens) if (token.children) linkTokens(token.children, 'CHANGELOG.md')
    // A headline in the changelog follows these changes when a release is tagged.
    const headline = tokens[0]?.tag === 'h3' ? tokenText(tokens[1].children) : null
    const notes = releaseSections(headline ? tokens.slice(3) : tokens, version)
    const points = notes.changes.slice(0, 3).map((change) => change.title)
    save('release-' + version, notes)
    search.push({ title: date ? 'v' + version : 'Unreleased', group: 'Changelog', path })
    return { version, date, path, headline, points }
  })
}

export function generateGuides() {
  mkdirSync(output, { recursive: true })
  const fonts = ['inter', 'newsreader', 'jetbrains-mono']
  const licenses = fonts.map((name) =>
    read('site/node_modules/@fontsource-variable/' + name + '/LICENSE'),
  )
  writeFileSync(join(root, 'site/public/font-licenses.txt'), licenses.join('\n\n'))
  const search = [
    {
      title: 'Protocol race · HTTP/1.1, HTTP/2 and HTTP/3',
      group: 'Benchmarks',
      path: '/benchmarks/race',
    },
    {
      title: 'Load replay · Throughput, p99, CPU and memory',
      group: 'Benchmarks',
      path: '/benchmarks/replay',
    },
    {
      title: 'Capacity calculator · Server sizing',
      group: 'Benchmarks',
      path: '/benchmarks/capacity',
    },
  ]
  for (const g of guides) render(g, search)
  const releases = releaseNotes(search)
  const demo = 'examples/docs_playground.mojo'
  const source = read(demo)
  const cards = [
    ['hello', 'def hello(', '@fieldwise_init'],
    ['scores', '@fieldwise_init', 'async def ticks('],
    ['ticks', 'async def ticks(', 'def main('],
  ].map(([id, first, last]) => {
    const start = source.indexOf(first)
    const end = source.indexOf(last, start)
    if (start === -1 || end === -1) throw new Error('Missing playground handler ' + id)
    const code = source.slice(start, end).trimEnd()
    return { id, code, html: highlight(code, 'mojo') }
  })
  save('playground', { cards, path: guides.find((g) => g.file === demo).path })
  const example = read('examples/hello_server.mojo').split('\n')
  const ticker = example.findIndex((l) => l.startsWith('async def ticker('))
  const start = example.findIndex((l, i) => i > ticker && l.trim() === 'var i = 0')
  const end = example.findIndex((l, i) => i > start && l.trim() === 'return 0')
  if (ticker < 0 || start < 0 || end < 0) throw new Error('Check the streaming example')
  const lines = example.slice(start, end + 1).map((line, i) => ({
    number: start + i + 1,
    code: line.slice(4),
    html: highlight(line.slice(4), 'mojo'),
  }))
  save('navigation', { guides, search, releases, github })
  save('ticker', {
    source: guides.find((g) => g.file === 'examples/hello_server.mojo').path,
    lines,
  })
  return [...guides, ...releases].map((g) => g.path)
}

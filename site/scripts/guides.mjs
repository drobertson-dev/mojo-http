// Keep the public guides explicit. Reports and contributor notes stay on GitHub.
import { mkdirSync, readFileSync, statSync, writeFileSync } from 'node:fs'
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
const sourceRef =
  process.env.DOCS_REF ||
  process.env.VERCEL_GIT_COMMIT_SHA ||
  process.env.CF_PAGES_COMMIT_SHA ||
  'docs/restructure'
const source = github + '/blob/' + sourceRef + '/'
const guides = [
  ['getting-started', 'GETTING-STARTED', 'Your first server', 'Start here'],
  ['architecture', 'ARCHITECTURE', 'Architecture', 'Start here'],
  ['api', 'API', 'Typed JSON APIs', 'Guides'],
  ['templates', 'TEMPLATES', 'HTML templates', 'Guides'],
  ['static-sites', 'STATIC-SITES', 'Static sites', 'Guides'],
  ['outbound', 'OUTBOUND', 'Outbound HTTP', 'Guides'],
  ['asgi', 'ASGI', 'Python ASGI', 'Guides'],
].map(([slug, file, title, group]) => ({
  slug,
  file: 'docs/' + file + '.md',
  title,
  group,
  path: '/docs/' + slug,
}))

for (const [lang, grammar] of Object.entries({ python, sh: shell, json, toml: ini, html: xml }))
  hljs.registerLanguage(lang, grammar)
hljs.registerLanguage('mojo', (h) => ({
  keywords: {
    keyword:
      'import from as def fn struct async await for in if not elif else while ref mut out var comptime raises try except return break continue pass trait alias staticmethod and or raise',
    literal: 'True False None',
    type: 'Int Float64 Bool String StringSpan List Optional Self Request Response Router Stream',
  },
  contains: [
    h.HASH_COMMENT_MODE,
    h.QUOTE_STRING_MODE,
    h.APOS_STRING_MODE,
    h.NUMBER_MODE,
    { scope: 'meta', begin: /@\w+/ },
    { scope: 'title', begin: /\b\w+(?=\()/ },
  ],
}))
const md = new MarkdownIt({ html: false, linkify: false })
const esc = md.utils.escapeHtml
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
// Translate repository links to local routes when a guide is published.
function resolveLink(origin, href) {
  if (!href || /^(?:[a-z]+:|#|\/)/i.test(href)) return href
  const [rel, fragment] = href.split('#')
  const file = posix.normalize(posix.join(posix.dirname(origin), rel))
  const guide = guides.find((g) => g.file === file)
  const inTree = statSync(join(root, file)).isDirectory()
  const target = inTree ? github + '/tree/' + sourceRef + '/' + file : source + file
  return (guide?.path || target) + (fragment ? '#' + fragment : '')
}
function render(g) {
  const tokens = md.parse(read(g.file), {})
  const slugger = new GithubSlugger()
  const contents = []
  const title = tokens[1].content
  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i]
    if (token.type === 'heading_open') {
      const label = tokens[i + 1].children.map((t) => t.content).join('')
      const id = slugger.slug(label)
      token.attrSet('id', id)
      if (token.tag === 'h2') contents.push({ label, id })
    }
    for (const node of token.children || []) {
      if (node.type === 'link_open') node.attrSet('href', resolveLink(g.file, node.attrGet('href')))
    }
  }
  const html = md.renderer.render(tokens.slice(3), md.options, {})
  save(g.slug, { title, contents, html })
  return contents
}
export function generateGuides() {
  mkdirSync(output, { recursive: true })
  const fonts = ['inter', 'newsreader', 'jetbrains-mono']
  const licenses = fonts.map((name) =>
    read('site/node_modules/@fontsource-variable/' + name + '/LICENSE'),
  )
  writeFileSync(join(root, 'site/public/font-licenses.txt'), licenses.join('\n\n'))
  const search = []
  for (const g of guides) {
    for (const section of render(g)) {
      search.push({ title: section.label, group: g.title, path: g.path + '#' + section.id })
    }
  }
  const releases = [...read('CHANGELOG.md').matchAll(/^## (\d+\.\d+\.\d+) \(([\d-]+)\)$/gm)].map(
    ([, version, date]) => ({ version, date }),
  )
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
  save('navigation', { guides, search, releases, github, source })
  save('ticker', { start: ticker + 1, end: end + 1, lines })
  return guides.map((g) => g.path)
}

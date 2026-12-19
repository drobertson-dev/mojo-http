import { releases, github } from '../generated/navigation.json'

const highlights = {
  unreleased: {
    title: 'Built on Mojo 1.3.0; cheaper HTTP/3 and JSON; forms read as Starlette reads them',
    points: [
      "The toolchain is Mojo 1.3.0 with this project's patches: 28 of the 78 it carried on 1.2.0 are no longer needed.",
      "HTTP/3 requests cost 40% less of the server's own CPU: header values decoded once, responses written in one piece, QUIC's in-order fast paths.",
      'JSON documents cost 28% less CPU a request: strings without escapes copied as they came, one parse loop, floats written in place.',
      'read_form reads a whole form in a plain handler, and urlencoded forms keep to Starlette\'s limits.',
    ],
  },
  '0.0.10': {
    title: 'Fixed memory budgets for large applications',
    points: [
      'A fixed memory_budget now recovers from the memory your application held before its first connection.',
      'One crossing no longer closes every large connection when the application holds most of the budget.',
      'The PyPI and conda package pages link to mojohttp.dev.',
    ],
    guide: ['Memory budget', '/docs/deploying#memory'],
  },
  '0.0.9': {
    title: 'ASGI startup in virtual environments',
    points: [
      'The launcher finds the standard library for the Python interpreter running your app.',
      'This fixes missing _socket errors on affected CPython 3.12 and 3.13 builds.',
      'The PyPI wheel includes the changes from v0.0.8, which shipped on conda only.',
    ],
    guide: ['ASGI startup', '/docs/asgi#how-startup-works'],
  },
  '0.0.8': {
    title: 'Memory budgets, native dictionaries and HTTP/2-only listeners',
    points: [
      'Workers can close large connections when memory usage crosses a shared threshold.',
      'Dict[String, T] now works with JSON encoding, validation and OpenAPI schemas.',
      'Set h1 = false to reserve a TCP listener for HTTP/2.',
    ],
    guide: ['Memory budget', '/docs/deploying#memory'],
  },
  '0.0.7': {
    title: 'Lighter connections and faster templates',
    points: [
      'Idle connections now release more of their memory between requests.',
      'Rendering the same 201-row fortunes page took 300,000 instructions, down from 564,000.',
      'Large responses need fewer writes. A TLS fix keeps connections open after file responses.',
    ],
    guide: ['HTML templates', '/docs/templates'],
  },
  '0.0.6': {
    title: 'Security fixes and compiler repairs',
    points: [
      'This release includes fixes from the project’s security review and 30 compiler and standard library repairs.',
      'Hash values can differ across processes. Store a stable identifier if a value needs to survive a restart.',
      'Named temporary files now require a new filename.',
    ],
    guide: ['Toolchain', '/docs/building#the-toolchain'],
  },
  '0.0.5': {
    title: 'Static files and HttpArena',
    points: [
      'Static file responses stay inside the configured root. The server also checks the Host field.',
      'Remote PostgreSQL connections verify the server certificate by default.',
      'This is the version measured in the November HttpArena run.',
    ],
    guide: ['Benchmark results', '/benchmarks'],
  },
  '0.0.4': {
    title: 'Middleware and signed sessions',
    points: [
      'Add rate limits and signed sessions through middleware.',
      'Handlers can now run directly in the calling task.',
      'This is the first release built with the project’s patched Mojo compiler.',
    ],
    guide: ['Middleware', '/docs/api#middleware'],
  },
  '0.0.3': {
    title: 'Shutdown and listener fixes',
    points: [
      'Every unfinished task gets a turn to return during shutdown.',
      'Two servers starting at the same time can no longer claim the same Unix socket path.',
    ],
    guide: ['Graceful shutdown', '/docs/deploying#stopping'],
  },
  '0.0.2': {
    title: 'First maintenance release',
    points: [
      'Nine fixes from the first release review each have a regression test.',
      'A Unix listener preserves regular files at its socket path.',
    ],
    guide: ['Runtime', '/docs/architecture#the-runtime'],
  },
  '0.0.1': {
    title: 'The first release',
    points: [
      'The native runtime, HTTP server and clients ship together.',
      'Build a typed API, render HTML or serve an existing Python app through ASGI.',
    ],
    guide: ['Your first server', '/docs/getting-started'],
  },
}
// The repository starts tagging releases at v0.0.4.
const firstTag = releases.findIndex((r) => r.version === '0.0.4')
export const versions = releases.map((r, i) => {
  const description = highlights[r.version] || {
    title: r.headline || 'Release ' + r.version,
    points: r.points,
  }
  const label = r.date ? 'v' + r.version : 'Unreleased'
  const dateLabel =
    r.date &&
    new Date(r.date).toLocaleDateString('en-GB', {
      day: 'numeric',
      month: 'short',
      year: 'numeric',
      timeZone: 'UTC',
    })
  const compare =
    i < firstTag
      ? github + '/compare/v' + releases[i + 1].version + '...' + (r.date ? label : 'main')
      : null
  return { ...r, ...description, label, dateLabel, compare }
})

# Mojo HTTP documentation site

Nuxt prerenders the guides, benchmark results and changelog. You need
Node.js 24.15 or newer in the 24.x series and npm. The static build reads
files from the parent repository and never invokes the Mojo compiler.

## Run locally

From `site/`, install the locked dependencies and start the development server.

```sh
npm ci
npm run dev
```

Restart the development server after editing Markdown or a source example.
The content step runs when Nuxt reads its configuration.

## Check the production output

Run `npm run generate` from `site/`. The deployable directory is
`site/.output/public`. To preview it with Mojo HTTP, follow the
[static site guide](../docs/STATIC-SITES.md). The optional server binds
to loopback by default and takes a directory and a port.

## Content

- [The guide list](scripts/guides.mjs) selects files from [docs](../docs/).
  Unlisted reference documents link to GitHub. The build generates a
  section index for search and extracts the streaming loop from
  [hello_server.mojo](../examples/hello_server.mojo).
- [Release dates and versions](../CHANGELOG.md) come from the changelog.
  Add a short reader-facing summary in [changelog.vue](app/pages/changelog.vue)
  when cutting a release. Unreleased changes have their own link.
- [The results](app/arena.json) are a snapshot of
  [HttpArena's 30 November 2026 run](https://github.com/http-arena/HttpArena/pull/1893#issuecomment-7278567672).
  Each row contains the configuration, profile, connection count and RPS.
  Update the label, source, date and rows together for a new official run.

## Static hosting

Keep the repository root as the project root so the build can read
the Markdown and examples. Select a static build preset. The same output
works on Vercel or Cloudflare Pages.

| Setting | Value |
| --- | --- |
| Install | `npm --prefix site ci` |
| Build | `npm --prefix site run generate` |
| Output | `site/.output/public` |

If the host has one command field, join the two commands with `&&`.
The source links use the host's Git commit when available. Set
`DOCS_REF` to select a specific revision for a local or custom build.

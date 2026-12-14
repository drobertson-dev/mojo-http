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

Run `npm run generate` and then `npm run check` from `site/`. The check verifies
local pages, anchors, search results and release links. The deployable directory is
`site/.output/public`. To preview it with Mojo HTTP, follow the
[static site guide](../docs/STATIC-SITES.md). The optional server binds
to loopback by default and takes a directory and a port.

## Playground

The default build includes a static playground with labelled sample
responses. For a live preview, follow [Run the playground](../docs/STATIC-SITES.md#run-the-playground).
Set `MOJO_HTTP_PLAYGROUND=1` during generation only when the host serves
the same-origin `/_demo/` routes. [The example server](../examples/docs_playground.mojo)
serves both the site and three fixed handlers on one worker.

The playground reads the handler source during generation. With the
example server running, use `npm run check -- --live 8080` from `site/`
to compare the [samples](app/utils/playground.js) with the live responses.
Use the port you chose when starting the server. Only a live run shows
timings. The browser and the origin can see different protocols if a
proxy sits between them.

## Content

- [The guide list](scripts/guides.mjs) selects the guides, references and
  source files to publish. Add new files there before linking to them from
  a guide. Only the selected articles and examples get their own local URLs.
  The compiler also indexes section headings and ASGI launcher flags for search.
- The homepage reads its streaming loop from
  [hello_server.mojo](../examples/hello_server.mojo). The code theme picker offers
  [One Dark Pro](https://github.com/Binaryify/OneDark-Pro) by default
  and the [Mojo manual](https://mojolang.org/docs/manual/) dark palette.
  Published examples use `async` and `await`, including excerpts from older releases.
- Each entry in [the changelog](../CHANGELOG.md) gets a local page. Add the
  highlights and a related documentation link in
  [releases.js](app/utils/releases.js) when preparing a release. The first
  tagged version is `v0.0.4`. Compare links start at the following release.
- The diagram map in [guides.mjs](scripts/guides.mjs) uses heading IDs.
  Keep it in sync with the Markdown when renaming headings. The illustrations
  live in [GuideVisual.vue](app/components/GuideVisual.vue),
  [ArchitectureVisual.vue](app/components/ArchitectureVisual.vue) and
  [StreamTimeline.vue](app/components/StreamTimeline.vue).
- [The results](app/arena.json) are the direct and nginx rows from
  [HttpArena’s 30 November 2026 run](https://github.com/http-arena/HttpArena/pull/1893#issuecomment-7278567672).
  Each row contains the configuration, profile, connection count and RPS.
  Update the label, source, date and rows together for a new official run.
  Development measurements cited by the guides and release notes have
  a separate page at `/docs/measurements`.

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

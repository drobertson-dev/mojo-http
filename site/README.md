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

## Publish

Cloudflare Pages builds the site from `main` and serves it at
[mojohttp.dev](https://mojohttp.dev). The project is connected to this
repository with these settings.

| Setting | Value |
|---|---|
| Production branch | `main` |
| Root directory | `site` |
| Build command | `npm run build` |
| Build output directory | `dist` |
| `NODE_VERSION` | `24.15.0` |

On Cloudflare’s builders Nuxt writes the static site to `site/dist`.
Elsewhere it writes `site/.output/public`, which is what `npm run check`
reads. So the check runs in [the site workflow](../.github/workflows/site.yml),
on every push to `main` and on every pull request, and not in Cloudflare’s
build command.

Build watch paths of `site/*`, `docs/*`, `examples/*` and `CHANGELOG.md`
keep other pushes from rebuilding the site. A page that shows a source
file from outside those paths is then refreshed by the next change inside
them.

Cloudflare builds the static playground. It cannot serve the `/_demo/`
routes, so `MOJO_HTTP_PLAYGROUND` stays unset there.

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

## Performance demos

The HttpArena throughput table at `/benchmarks` uses the published run.
The conformance and resilience totals come from [local checks](../docs/PROTOCOLS.md#httparena-checks).
The other tabs
use separate, dated measurements from the docs examples. No page starts a
load generator. A normal static build works with no demo servers.

### Protocol race

`/benchmarks/race` replays recorded browser arrivals for three sets of 96
tiles. Each origin serves the same files with browser caching disabled.
The browser checks `nextHopProtocol` against the server’s `X-Mojo-Protocol`
on each response. Missing observations and protocol fallbacks exclude
that lane. The timers cover response bodies and exclude image decoding.

For live mode, build [the tile server](../examples/docs_race.mojo) from
the repository root on Linux x86-64 with the pinned toolchain and AWS-LC.

```sh
node site/scripts/tiles.mjs
pixi run sh -c 'mojo build -I . -Xlinker -L"$CONDA_PREFIX/lib" -Xlinker -lcrypto-awslc -Xlinker -rpath -Xlinker "$CONDA_PREFIX/lib" examples/docs_race.mojo -o build/docs_race'
```

Run each command separately, using valid certificate and key files
outside the directory containing the public tiles.

```sh
./build/docs_race h1 8441 build/tiles "$CERT" "$KEY"
./build/docs_race h2 8442 build/tiles "$CERT" "$KEY"
./build/docs_race h3 8443 build/tiles "$CERT" "$KEY"
```

The default bind address is loopback. `PREVIEW_HOST` selects an interface.
All three origins need TCP. The third also needs UDP on the same port.
Use distinct ports to keep browser connections separate. The third server
advertises HTTP/3 via Alt-Svc. A browser may stay on HTTP/2.

Pass three direct HTTPS origins in protocol order at build time.
For example, with a trusted certificate for `demo.example.com`, use
`MOJO_HTTP_RACE_ORIGINS=https://demo.example.com:8441,https://demo.example.com:8442,https://demo.example.com:8443`.
This adds a Live switch. Keep the records for these origins DNS-only.
A CDN that terminates TLS measures its own protocol negotiation.
The docs themselves can stay on Vercel or Cloudflare Pages.

To replace [the recording](app/race.json), build the tile server and run
`python3 site/scripts/record-race.py` from the repository root. This needs
Chromium, OpenSSL and the Playwright Python package. It generates a
temporary certificate, pins its public key for the test browser and selects
QUIC for the third loopback port. The same [browser code](app/utils/race.js)
runs in both modes. Each run records the arrival times of all 288 tiles.
The replay stretches the clock for readability. A local run says little
about which protocol will finish first over the internet.

### Load replay and capacity

The two views share [one recording](app/load.json). To refresh it, use a
Linux machine with cgroup v2, Go and the pinned Mojo compiler. Start from
a clean checkout with the site already generated. Run from the repository root.

```sh
pixi run mojo build -I . examples/docs_playground.mojo -o build/docs_playground
go build -o build/httpload bench/tools/httpload/main.go
python3 site/scripts/record-load.py
```

The recorder starts temporary loopback servers. It measures two handlers,
three connection counts and nine fixed rates up to 90,000 requests/s.
Each step offers traffic for two seconds, then waits for completion.
Run it on a separate development machine, away from visitor traffic.
The calculator uses the first measured rate at or above the requested
peak. It withholds an estimate if the sample fell more than 2% short of
the offered rate. RSS covers the server process during these responses
only. Keep the OS, kernel sockets and other applications in a separate
memory budget. Run `npm --prefix site run generate` and
`npm --prefix site run check` after updating the data.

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
  release headline as a `###` heading just below the version. The first
  three bold change titles become highlights automatically. To customise
  them or add a guide link, edit [releases.js](app/utils/releases.js). The first
  tagged version is `v0.0.4`. Compare links start at the following release.
- The diagram map in [guides.mjs](scripts/guides.mjs) uses heading IDs.
  Keep it in sync with the Markdown when renaming headings. The illustrations
  live in [GuideVisual.vue](app/components/GuideVisual.vue),
  [ArchitectureVisual.vue](app/components/ArchitectureVisual.vue),
  [MemoryBudget.vue](app/components/MemoryBudget.vue) and
  [StreamTimeline.vue](app/components/StreamTimeline.vue).
- [The results](app/arena.json) are the direct and nginx rows from
  [HttpArena’s 30 November 2026 run](https://github.com/http-arena/HttpArena/pull/1893#issuecomment-7278567672).
  Each row contains the configuration, profile, connection count and RPS.
  Update the label, source, date and rows together for a new official run.
  Development measurements cited by the guides and release notes have
  a separate page at `/docs/measurements`.

## Static hosting

The [Cloudflare Pages project](#publish) builds from the `site` directory.
See the [static site guide](../docs/STATIC-SITES.md#cloudflare-pages) for
the local preview and hosting options.

For Vercel or another host with separate install and build commands,
keep the repository root as the project root and select a static preset.

| Setting | Value |
| --- | --- |
| Install | `npm --prefix site ci` |
| Build | `npm --prefix site run generate` |
| Output | `site/.output/public` |

If the host has one command field, join the two commands with `&&`.

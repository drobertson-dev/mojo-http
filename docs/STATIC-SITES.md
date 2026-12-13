# Serve a static site

Mojo HTTP can serve a directory of generated HTML, CSS, JavaScript and
fonts. The [preview server](../examples/static_site.mojo) runs on
`127.0.0.1` and serves the files directly. You can publish the same
directory to a static host without shipping a server binary.

## Build the preview server

From a [configured checkout](BUILDING.md#building), compile the example once.

```sh
pixi run mojo build -I . examples/static_site.mojo -o build/static_site
```

Try a small site with a nested page.

```sh
mkdir -p build/preview/docs/getting-started
printf '<h1>Home</h1>' > build/preview/index.html
printf '<h1>Getting started</h1>' > build/preview/docs/getting-started/index.html
./build/static_site build/preview 8080
```

Open [the home page](http://127.0.0.1:8080/) and
[the nested page](http://127.0.0.1:8080/docs/getting-started).
Press Ctrl+C to stop the server. The default address only accepts local
connections. Set `PREVIEW_HOST` to a specific interface when another
machine or a preview proxy needs to connect.

## Preview a Nuxt build

In a Nuxt project with a `generate` script that runs `nuxt generate`, run
`npm run generate`. Nuxt writes the site to `.output/public`.
For this repository’s docs, run `npm ci` and `npm run generate` inside `site/`.
Then run this command from the repository root.

```sh
./build/static_site site/.output/public 8080
```

Use the generated public directory as the root. Keep the project sources
and build configuration outside it. Rebuild the site after editing a page.
The preview server picks up replaced files while it runs.

## Check a direct link

For a site with a `/docs/getting-started` page, try these requests in
another terminal.

```sh
curl -I http://127.0.0.1:8080/docs/getting-started
curl -I http://127.0.0.1:8080/docs/getting-started/
curl -I http://127.0.0.1:8080/missing-page
```

Both forms of the first URL resolve to `docs/getting-started/index.html`.
If a page works through the site's navigation but returns 404 on refresh,
check that [Nuxt prerendered it](https://nuxt.com/docs/4.x/getting-started/prerendering)
and that its HTML file exists in the output.

The example wraps an empty `Router` in [`Static`](PROTOCOLS.md#static-files).
`Static` handles GET and HEAD requests for files and directory indexes.
The router returns 404 for an unknown path. This makes it easy to spot
missing pages before publishing.

## Publish the same files

For static hosting, publish the contents of `.output/public`. The host
serves requests, so its build only needs the site's dependencies. Keep
the Mojo example for local previews or CI checks. For a self-hosted service,
run a compiled server on a host you control and follow the
[deployment guide](DEPLOYING.md).

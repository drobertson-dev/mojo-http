# mojo-http + Caddy

The `mojo-http` entry's image, unchanged, behind Caddy: the
gateway profiles.

## Stack

- **Edge:** `caddy:2.10.2-alpine` with the `Caddyfile` in `proxy/`
- **Server:** the `mojo-http` entry, built from `../mojo-http`, on its
  plaintext port 8080 (no certificates are mounted, so it starts only its
  plaintext listeners)
- **Between them:** pooled, kept-alive HTTP/1.1 on the loopback interface

## Profiles

| Profile | Compose file | Edge |
|---|---|---|
| `gateway-64` | `compose.gateway.yml` | TLS with HTTP/2 on 8443; `/static/*` from disk with the `.br` and `.gz` twins; the rest to the server |
| `gateway-h3` | `compose.gateway-h3.yml` | The same, over HTTP/3 (QUIC on UDP 8443) |

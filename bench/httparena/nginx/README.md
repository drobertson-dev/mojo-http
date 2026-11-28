# mojo-http + nginx

The `mojo-http` entry's image, unchanged, behind stock nginx:
the gateway profiles and `production-stack`.

## Stack

- **Edge:** `nginx:1.27-alpine` with the configuration beside each compose
  file (`proxy/`, `proxy-h3/`, `proxy-production/`)
- **Server:** the `mojo-http` entry, built from `../mojo-http`, on its
  plaintext port 8080 (no certificates are mounted, so it starts only its
  plaintext listeners)
- **Between them:** pooled, kept-alive HTTP/1.1 on the loopback interface

## Profiles

| Profile | Compose file | Edge |
|---|---|---|
| `gateway-64` | `compose.gateway.yml` | TLS and HTTP/2 on 8443; `/static/*` from disk with the `.gz` twins (`gzip_static`); the rest to the server |
| `gateway-h3` | `compose.gateway-h3.yml` | The same with HTTP/3 as well, through nginx's `http_v3_module` |
| `production-stack` | `compose.production-stack.yml` | TLS and HTTP/2 on 8443; `/static/*` from disk; each `/api/*` request's JWT checked by HttpArena's shared `authsvc` (`auth_request`); `/public/*` and `/api/*` to the server |

## Notes

- `production-stack` is four services: the edge, HttpArena's `authsvc`
  unmodified, Redis, and the server.
- The server reads an item through an in-memory cache shared by its
  workers, then Redis, then PostgreSQL. A POST updates the row and drops
  both cached copies.
- `worker_processes` is set in each compose file to the size of the edge's
  CPU set, since nginx's `auto` counts the host's CPUs.

# manticore-ci-proxy

## What this is

A CI-only Docker image: [Caddy](https://caddyserver.com/) with a baked-in Caddyfile that puts HTTP Basic Auth in front of an ephemeral Manticore engine during the [search_api_manticore](https://www.drupal.org/project/search_api_manticore) Drupal module's GitLab CI. It mirrors the production topology of [dillix/manticore-docker](https://github.com/dillix/manticore-docker) — Caddy and Manticore as two containers on one network — minus TLS. It is never used in production.

## Why it exists

Manticore Search has no native authentication; in production, access is guarded by a Caddy reverse proxy with HTTP Basic Auth. The module's connector therefore sends authenticated requests, and CI must test that round-trip green — not skip it. A skipped auth test is a false-green anti-pattern: the suite passes while the auth path is never exercised. So CI needs a reverse proxy in front of the engine, just like prod, and this image is that proxy.

## CI test credentials (NOT secrets)

- **username:** `drupal`
- **password:** `test`

The password is bcrypt-hashed in the Caddyfile (hash generated with `caddy hash-password` from the pinned Caddy binary). These are fixed, public, CI-only test credentials. Committing them is safe because they guard an ephemeral Manticore engine that lives on the runner's internal job network for the lifetime of a single CI job — there is nothing to steal and nowhere to use them. They are deliberately separate from any real dillix production credentials and must never be reused anywhere else.

## Parity with prod

| Aspect | This image (CI) | [manticore-docker](https://github.com/dillix/manticore-docker) (prod) | Match? |
|---|---|---|---|
| Caddy version | `caddy:2.11.4-alpine` (pinned) | same pin | ✅ |
| Auth directive | `basic_auth` | `basic_auth` | ✅ |
| Password hashing | bcrypt via `caddy hash-password` | bcrypt via `caddy hash-password` | ✅ |
| Proxy target | `reverse_proxy manticore:9308` | `reverse_proxy manticore:9308` | ✅ |
| Site block / TLS | `:9308 { }` — plain HTTP, no TLS/ACME | `{$MANTICORE_DOMAIN} { tls ... }` — TLS via Let's Encrypt | ❌ deliberate |

The single deliberate difference is the site-block wrapper: the CI pipeline has no public domain and no port 80 reachable for an ACME challenge, so TLS is impossible there. The directives inside the block are verbatim from prod.

Note on ports: Caddy listens on `:9308` and forwards to `manticore:9308` — same number, different hosts (the proxy's listen port and the engine's HTTP API port). Intentional, not a typo.

**Maintenance:** the Caddy version pin must be bumped in lockstep with prod on the yearly maintenance pass. Bump deliberately, never float.

## Usage in GitLab CI

In `search_api_manticore`'s `.gitlab-ci.yml`, on job(s) running kernel/functional tests that need an authenticated Manticore:

```yaml
services:
  - name: manticoresearch/manticore:25.0.0
    alias: manticore
  - name: ghcr.io/dillix/manticore-ci-proxy:1.0.0
    alias: manticore-proxy
```

The `manticore` alias must be exactly that, because the baked-in Caddyfile forwards to `reverse_proxy manticore:9308` and resolves the name on the job network. Test code targets `http://manticore-proxy:9308` with Basic Auth (`drupal` / `test`); Caddy authenticates and forwards to the engine. Always pin an exact image version tag, never `latest`.

## Releasing

Push a `vX.Y.Z` git tag:

```sh
git tag v1.0.0
git push origin v1.0.0
```

GitHub Actions builds the image and pushes it to GHCR as `ghcr.io/dillix/manticore-ci-proxy:X.Y.Z` (plus `X.Y` and `latest`).

After the **first** publish, make the GHCR package public — Profile → Packages → `manticore-ci-proxy` → Package settings → Change visibility → Public — so drupalcode.org CI can pull it anonymously.

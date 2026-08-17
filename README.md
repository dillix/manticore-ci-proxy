# manticore-ci

## What this is

A CI-only Docker image: [Manticore Search](https://manticoresearch.com/) with engine-native authentication already bootstrapped, for the [search_api_manticore](https://www.drupal.org/project/search_api_manticore) Drupal module's GitLab CI. One container — the engine authenticates requests itself, so there is nothing in front of it.

It is never used in production. Production is [dillix/manticore-docker](https://github.com/dillix/manticore-docker).

## Why it exists

The module's connector sends authenticated requests, and CI must test that round trip green rather than skip it — a skipped auth test is a false green, where the suite passes while the auth path is never exercised. So CI needs an engine that actually demands credentials, and it needs to demand them the same way production does. Manticore authenticates natively, so this image bootstraps a user, grants it, and asserts that unauthenticated requests are refused before it reports ready.

Version 1.x did this with a Caddy reverse proxy in front of an unauthenticated engine, because the engine had no authentication of its own. That is no longer true, and the proxy is gone. See [Migrating from 1.x](#migrating-from-1x).

## Parity with production

What matches [dillix/manticore-docker](https://github.com/dillix/manticore-docker): the engine version, pinned to the same release in both; the authentication mechanism, engine-native in both rather than bolted on in front; the grant set the connector's user holds, `read`, `write` and `schema`; and HTTP Basic as the scheme the connector authenticates with. The credential path the tests exercise is the credential path production runs.

What deliberately does not match: **there is no TLS and no proxy hop here.** In production the connector reaches the engine through Caddy over HTTPS; in CI it reaches the engine directly on 9308 over plain HTTP. The scheme differs and one network hop is absent. This is not an oversight and it is not fixable: a CI pipeline has no public domain and no port 80 reachable for an ACME challenge, so there is no certificate to be had. Caddy's job in production is terminating TLS, not authenticating — authentication moved into the engine, which is the part CI reproduces exactly.

So a test passing here does not prove the TLS edge works. It proves the authenticated round trip works, which is what the module's connector actually implements.

## How to use it

In `search_api_manticore`'s `.gitlab-ci.yml`, on the job(s) running kernel and functional tests:

```yaml
variables:
  MANTICORE_URL: http://manticore:9308
  MANTICORE_USERNAME: drupal
  MANTICORE_PASSWORD: ci-test-password

.with-manticore: &with-manticore
  - alias: manticore
    name: ghcr.io/dillix/manticore-ci:3.0
    variables:
      searchd_not_terms_only_allowed: "1"
```

One service, not two. Pin at least `major.minor` — a patch release never changes the engine, so `3.0` picks up bootstrap fixes automatically without drifting off the engine version production runs. There is no `latest` to float across majors.

Then wait for it, and **poll for HTTP 200 specifically**:

```yaml
before_script:
  # Ready only on 200. The startup census is 000 -> 401 -> 403 -> 200: the 403
  # is the window between CREATE USER and the grants landing, so a loop that
  # accepts "anything other than 401" starts the suite against a user that
  # exists but has no permissions yet.
  - >-
    timeout 60 bash -c 'until [ "$(curl -s -o /dev/null -w "%{http_code}" -u
    "$MANTICORE_USERNAME:$MANTICORE_PASSWORD" -X POST "$MANTICORE_URL/sql?mode=raw"
    -d "query=SHOW STATUS")" = "200" ]; do sleep 2; done'
  # Negative guard: an unauthenticated request must be refused. This proves
  # searchd_auth actually took effect — if it were ever dropped, the engine
  # would answer 200 anonymously and every credential check in the suite would
  # be a false green. Same URL as the loop above, deliberately: a guard aimed
  # at a different endpoint than the tests use stops guarding the tests.
  - >-
    code=$(curl -s -o /dev/null -w "%{http_code}"
    -X POST "$MANTICORE_URL/sql?mode=raw" -d "query=SHOW STATUS");
    if [ "$code" != "401" ]; then
    echo "Auth guard: expected 401 from an unauthenticated request, got $code";
    exit 1; fi
```

The `manticore` alias is not load-bearing to the image the way it was to the 1.x proxy — nothing inside resolves it — but `MANTICORE_URL` must match whatever alias you choose.

`SHOW STATUS` is the right probe because it needs the `schema` grant, so a 200 proves the credential *and* the grants, not the credential alone.

## The credentials

- **username:** `drupal`
- **password:** `ci-test-password`

Overridable with `MC_CI_USER` and `MC_CI_PASSWORD`, but the defaults are what CI uses.

These are public by design. They guard an ephemeral engine reachable only on the runner's internal job network, for the lifetime of a single job — there is nothing to steal and nowhere to use it. They are deliberately separate from any real dillix production credential and must never be reused anywhere else.

Two constraints on any replacement password:

- **At least 8 characters.** The engine rejects anything shorter outright.
- **`[A-Za-z0-9_.-]` only.** Statements travel in a form-urlencoded body and land in a SQL string literal, so `&`, `=`, `+` or a quote would corrupt the request or the statement.

The same alphabet applies to the username. The entrypoint checks both before it does anything else and refuses to proceed if either fails — it logs the reason and stops the container rather than starting an engine that cannot serve its purpose.

## What the container does at startup

The bootstrap runs in the background while the stock entrypoint starts the daemon in the foreground, so `searchd` ends up as PID 1 and the container's lifetime is the daemon's lifetime. In order, it:

1. validates `MC_CI_USER` and `MC_CI_PASSWORD`;
2. polls `SHOW STATUS` as the CI user over HTTP Basic until it answers 200, for up to 30 seconds — an authenticated request is the only probe that distinguishes "listening" from "ready", since anonymous responses are byte-identical in both states;
3. bootstraps an `admin` account whose 32-character password is generated fresh at every container start and **stored nowhere** — nothing outside the entrypoint ever needs it;
4. creates the CI user;
5. grants `read`, `write` and `schema` on `*`;
6. re-runs the authenticated probe, so the credential is proven rather than assumed;
7. asserts that an *unauthenticated* request is refused with 401 — a 200 here is fatal, because it would mean authentication is not enforced at all;
8. logs `[ci-bootstrap] READY`.

Steps 3 to 5 are skipped on a restart: the probe in step 2 answers 200 on its first attempt and the container reports ready without mutating anything. The two verifications, steps 6 and 7, do re-run — they are cheap, and they are the whole point.

Cold start to the first authenticated 200 is roughly 1.5 seconds, of which the bootstrap itself is about half a second.

One cosmetic note, so it does not surprise anyone reading `ps` inside the image: the bootstrapper is left as a defunct process for the container's lifetime, because `searchd` as PID 1 does not reap it. One PID slot, no functional consequence, accepted deliberately — the only fix is a reaping init at PID 1, which is the slot this design gives to the daemon.

## When it fails

**The container exits rather than lingering.** This is deliberate. A service container that cannot serve its purpose should be dead: otherwise it stays `Up`, answers 401 to everything, and the job fails a minute later in the test suite, somewhere other than the cause. Failing as a *service* failure points at the actual problem.

**The exit code is 0.** The entrypoint stops the container by sending `SIGTERM` to PID 1, and `searchd` shuts down cleanly on `SIGTERM`, so the container's exit status says nothing about why it went away. **The reason is in the service log, not the exit status.** Look for:

```
[ci-bootstrap] FATAL: ...
```

GitLab does not surface service container logs by default. Turn them on with:

```yaml
variables:
  CI_DEBUG_SERVICES: "true"
```

Logs from every service container are then streamed into the job trace alongside the job's own output, each line prefixed with the container's alias — so the `FATAL` line appears inline, prefixed `manticore`. GitLab's [documentation](https://docs.gitlab.com/ci/services/) warns that this setting may reveal masked variables and that capturing service logs has storage and performance costs. For this image the first half of that warning does not apply: its credentials are public by design and already sit in plain text in the same `.gitlab-ci.yml`, so there is nothing here for the trace to leak. If your pipeline has other masked variables, that is a judgement call about those — but nothing about this service argues against switching it on when you need it.

## Version pinning

Image tags are plain semver — `3.0.0`, `3.0`. The tag does not name the engine, so use this table to find which engine a release carries:

| Image tag | Manticore engine |
|---|---|
| `2.0.0` | 27.1.5 |
| `3.0.0` | 29.0.2 |

Add a row when the engine changes, not on every release — a patch bump like `2.0.1` or `2.0.2` never changes the engine, so it carries the same row as `2.0.0` above. The engine a given image carries is also readable from the image itself, without pulling the README:

```sh
docker inspect --format '{{ index .Config.Labels "org.dillix.manticore-ci.engine-version" }}' \
  ghcr.io/dillix/manticore-ci:3.0.0
```

**This image and [dillix/manticore-docker](https://github.com/dillix/manticore-docker) must run the same engine version. Bumping one means bumping the other.** CI testing against a different engine than production defeats the purpose of the image — the whole reason it exists is that the authenticated round trip CI exercises is the one production runs. Bumping the engine here is what earns a new row above — not every release does, only the ones that change the engine.

There is no `latest` tag, and no bare-major tag either — only `X.Y.Z` and `X.Y` are published. A tag that floats across majors is exactly how you'd silently drift onto a different engine than production while nothing in the pipeline changes — that's what `latest` would do, so it isn't published. `3.0` floats only across patch releases within its minor, and that's enough: an engine change is always a new major (see [Versioning policy](#versioning-policy)), so nothing this workflow tags can drift the engine.

*(1.x is not in the table: those releases were the Caddy proxy and contained no engine of their own.)*

## Versioning policy

- **An engine version change is always a new major.** This image's major version tracks the engine it carries, not its own feature set — nothing else moves the major.
- **`latest` is deliberately not published.** A tag that floats across majors would drift onto a different engine than production with nothing in the pipeline signaling it.
- **No `-mc<engine>` suffix is used.** The engine version is not encoded into the tag itself; it lives in the [version-pinning table](#version-pinning) above and in the `org.dillix.manticore-ci.engine-version` label.

Previously this rule lived only in git tag messages.

## Releasing

Push an annotated `vX.Y.Z` git tag:

```sh
git tag -a v3.0.0 -m "Bump engine to 29.0.2"
git push origin v3.0.0
```

GitHub Actions pushes `ghcr.io/dillix/manticore-ci:X.Y.Z` and `:X.Y`. Before it builds anything it reads the engine version from the `Dockerfile`'s `FROM` line and checks it against the `org.dillix.manticore-ci.engine-version` label; if the version cannot be read, does not look like `N.N.N`, or disagrees with the label, the build fails in seconds. That guard is why the label can be trusted to say which engine an image carries.

Add the new release to the table under [Version pinning](#version-pinning) in the same commit.

## The GHCR package

**2.0.0 is the first release under the new name.** The proxy is gone, which breaks every consumer, so the major version moves and so does the package.

The old package, `manticore-ci-proxy`, keeps its `1.1.0` tag and stays public. Anything still pointing at it keeps working, untouched.

The new package, `manticore-ci`, came out publicly readable with no manual visibility step after the first publish. That is an observation about this one package, not documented GHCR behavior, so verify it rather than assume it holds for future publishes. Confirm an anonymous pull works with a token request against the registry API, which needs no local Docker login state:

```sh
token=$(curl -sf "https://ghcr.io/token?scope=repository:dillix/manticore-ci:pull" | jq -r .token)
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $token" https://ghcr.io/v2/dillix/manticore-ci/manifests/3.0.0
```

A `200` confirms it. `docker pull ghcr.io/dillix/manticore-ci:3.0.0` from somewhere with no `docker login ghcr.io` in effect works too, less precisely.

If it fails, the package came up private and must be flipped by hand under **Profile → Packages → `manticore-ci` → Package settings → Change visibility → Public** — until that is done, CI on drupalcode.org cannot pull the image at all.

The 1.x README carried a note that the published package name did not match the repository name. That was true only while `manticore-ci-proxy` was the only package this repository had published; publishing 2.0.0 creates `manticore-ci`, which matches, and the note is removed here because it stopped being true at that publish.

## Migrating from 1.x

1. **Two services become one.** Delete the `manticore-proxy` service. The engine service keeps its `manticore` alias and its `searchd_not_terms_only_allowed` variable, and its image becomes `ghcr.io/dillix/manticore-ci:3.0`.
2. **`MANTICORE_URL`** goes from `http://manticore-proxy:8080` to `http://manticore:9308` — the engine directly, on its own HTTP port. The 8080 listener existed only because two containers could not both bind 9308 in a shared Kubernetes pod; with one container there is no collision left to avoid.
3. **`MANTICORE_PASSWORD`** goes from `test` to something at least 8 characters — `ci-test-password` to match the image default. `test` is rejected by the engine, so this one is not optional.
4. **Delete the first, anonymous wait loop.** Do not retarget it. Under engine-native auth that request is 401 forever and `curl -sf` treats 401 as failure, so the loop can never exit and the job dies at its own 60-second `timeout`. There is no anonymous readiness signal to point it at — that is exactly what makes the authenticated poll necessary.
5. **The second, authenticated wait loop survives.** It needs its host changed, and its success condition tightened from `curl -sf` to an explicit `= "200"` — see [How to use it](#how-to-use-it) for why 403 matters here.
6. **The negative 401 guard survives** and gets stronger. It used to catch the proxy failing to bind and its alias resolving to the unauthenticated engine instead. Retargeted at the engine, it now proves something more fundamental: that `searchd_auth` took effect at all. Keep it.

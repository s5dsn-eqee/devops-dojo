# OpenMetadata 1.11.7 + Keycloak 26.7.0 (custom-oidc, confidential client)

Local Docker Compose stack: OpenMetadata authenticates against Keycloak via
`custom-oidc` with a confidential client. The realm is provisioned from a
committed export — a cold `docker compose up -d` needs **zero clicks in any
admin UI**, and everything runs on plain `localhost` (no `/etc/hosts`
edits, no sudo).

New to OIDC? Read the big comment block at the top of `docker-compose.yml`
first — it walks through the login flow and defines issuer / discovery /
JWKS / id_token in plain words. This README covers running the stack and
the traps.

## Image pins

| Service | Image | arm64 |
|---|---|---|
| OpenMetadata server + migrations | `docker.getcollate.io/openmetadata/server:1.11.7` | native |
| OpenMetadata MySQL | `docker.getcollate.io/openmetadata/db:1.11.7` | native |
| Elasticsearch | `docker.elastic.co/elasticsearch/elasticsearch:8.11.4` | native |
| Keycloak | `quay.io/keycloak/keycloak:26.7.0` | native |

Notes on the pins:

- OpenMetadata moved its images to the **`docker.getcollate.io`** registry;
  the old `openmetadata/*` Docker Hub repos still exist but the getcollate
  registry is what the 1.11.7 release compose ships. Same multi-arch
  manifests (amd64 + arm64) either way.
- The 1.11.7 release pairs with **Elasticsearch 8.11.4** (the release no
  longer ships an OpenSearch compose variant), so that is what this stack
  uses.
- Keycloak is **26.7.0 exactly**. Do not "round down" to 26.6.0/26.6.1 —
  those exit with code 1 during `--import-realm`.
- All four images publish native `linux/arm64` manifests, so **no
  `platform:` overrides and no Rosetta are needed** on Apple Silicon. (If
  you change a pin, re-check: `docker manifest inspect <image> | grep arch`.)

## Prerequisites (macOS / Apple Silicon)

**Docker Desktop memory ≥ 8 GB** (Settings → Resources → Memory).
OpenMetadata + Elasticsearch + MySQL + Keycloak together need it. The
default allocation is lower, and the failure mode is *not* an obvious OOM
message — it looks like a random container (usually Elasticsearch or the
OM server) dying partway through startup.

That's it. No `/etc/hosts` entries — see "The localhost trick" below for
why that usually *is* required and how this stack avoids it.

## Run it

```sh
docker compose up -d          # first boot: ~3-5 min (migrations + server start)
./scripts/smoke-test.sh       # <10s, no browser
```

Then open <http://localhost:8585> — you are redirected to Keycloak's login
page. **Type an OpenMetadata user there, e.g. `alice` / `alice-pass`** —
NOT `admin`/`admin` (that's the Keycloak *admin console* account, it is not
a realm user and cannot log into OpenMetadata).

Users (all `emailVerified`, non-temporary passwords, defined in
`keycloak/realm-export.json`):

| user | password | email | role |
|---|---|---|---|
| `alice` | `alice-pass` | alice@example.com | OM admin |
| `bob` | `bob-pass` | bob@example.com | regular |
| `carol` | `carol-pass` | carol@other.org | negative test (wrong domain) |

Keycloak admin console: <http://localhost:8080/admin> (`admin`/`admin`) —
useful for poking around, but **never required**: users live in
`keycloak/realm-export.json`. To add/change users, edit that file and
recreate from scratch (`docker compose down -v && docker compose up -d`;
the realm is only imported into an empty Keycloak).

`.env` is optional — the stack boots green with the defaults baked into
`docker-compose.yml`. Copy `.env.example` to `.env` only to override.

## The localhost trick (read before "fixing" the networking)

OIDC's hardest local-dev problem: the browser and the OpenMetadata backend
must both reach Keycloak **under the same URL**, because the `iss` claim
inside every token is compared byte-for-byte against
`AUTHENTICATION_AUTHORITY`. Normally `localhost:8080` means Keycloak to
your browser but "myself" to the OM container, which forces people into
`/etc/hosts` entries or dedicated hostnames.

This stack sidesteps that: `openmetadata-server` runs with
`network_mode: "service:keycloak"`, i.e. **inside Keycloak's network
namespace**. `localhost:8080` is Keycloak from the browser *and* from
inside the OM process, so one URL works everywhere and the issuer always
matches.

Consequences to be aware of:

- All published ports (8080, 8585, 8586) are declared on the `keycloak`
  service — joined containers can't publish their own.
- Never restart `keycloak` alone (`docker compose restart keycloak` kills
  the shared namespace under omd-server). Restart the pair:
  `docker compose up -d` handles ordering correctly.

## Smoke test

`scripts/smoke-test.sh` password-grants an **`id_token`** (not an
access_token — OpenMetadata authenticates users with the id_token) for each
user straight from Keycloak's token endpoint (direct access grants are
enabled on the client for exactly this), then calls
`GET /api/v1/users/loggedInUser`:

- `alice` → 200, email matches, `isAdmin: true`
- `bob` → 200, not admin (first login 404s, the script signs him up and
  retries — same thing the UI does)
- no token / garbage token → 401 each
- with `ENFORCE_PRINCIPAL_DOMAIN=true` exported: `carol` → rejected

From-cold reproducibility: `docker compose down -v && docker compose up -d`
gives a green run again — named volumes only, no bind-mounted state.

## Flipping on domain enforcement

`AUTHORIZER_ENFORCE_PRINCIPAL_DOMAIN` starts **false** while stabilising.
Once the smoke test is green:

```sh
ENFORCE_PRINCIPAL_DOMAIN=true docker compose up -d
ENFORCE_PRINCIPAL_DOMAIN=true ./scripts/smoke-test.sh
```

alice/bob (`example.com`) still pass; carol (`other.org`) must now be
rejected. That rejection is the proof the flag actually works.

## How the auth wiring fits together

Confidential mode needs **both** config blocks on the server; each covers
half the flow and one without the other half-works in confusing ways:

- `AUTHENTICATION_*` — the **JWT filter**: validates the bearer token on
  every API request (issuer, signature via JWKS, principal claims).
- `OIDC_*` — the **pac4j login flow**: the browser redirect to Keycloak,
  the `/callback` code exchange using the client secret.

Symptoms of having only one: API calls work with a hand-obtained token but
the login button loops (missing `OIDC_*`), or the browser logs in but every
API call 401s (broken `AUTHENTICATION_*`).

## Landmines (kept here so nobody re-learns them)

- **`AUTHENTICATION_AUTHORITY` is the realm root**
  (`http://localhost:8080/realms/omd`), *not* the
  `/protocol/openid-connect/auth` path.
- **`AUTHENTICATION_PUBLIC_KEYS` carries two URLs**: Keycloak's JWKS *and*
  OpenMetadata's own (`http://localhost:8585/api/v1/system/config/jwks`).
  Drop the second and ingestion-bot tokens stop validating while UI login
  still looks fine.
- **Self-signup must stay enabled** (`AUTHENTICATION_ENABLE_SELF_SIGNUP=true`).
  OpenMetadata creates users on first SSO login; with it off, every new
  user's login fails with no useful error.
- **Stay on RS256.** Other signature algorithms reportedly don't behave as
  documented on either side.
- **Claim order matters** in
  `AUTHENTICATION_JWT_PRINCIPAL_CLAIMS=[email, preferred_username, sub]` —
  the first claim present becomes the principal. `email` first is what makes
  principal-domain enforcement meaningful.
- **First browser login may 404** on the callback and succeed on retry.
  Known upstream issue — do **not** start rewriting config over it; just
  retry. (The smoke test's signup-and-retry handles the API-side flavour of
  the same thing.)
- **`admin`/`admin` cannot log into OpenMetadata.** It's Keycloak's own
  console account, not a user in the `omd` realm. Use `alice`/`alice-pass`.
- **Firefox may silently upgrade `http://localhost:...` to `https://`**
  (HTTPS-Only mode) and then report "can't connect". Type `http://`
  explicitly or add an exception.

## Toward the real world (HTTPS)

Work IdPs are HTTPS-only. The mechanics this stack skips are: Keycloak
serving TLS, and — the part that actually bites — **teaching the
OpenMetadata JVM to trust the IdP's CA** (mount the CA bundle, import into
the truststore), otherwise the server-side code-for-token exchange fails
with `PKIX path building failed` while browser login looks fine. Locally
that's reproducible with `mkcert` playing the corporate CA; deliberately
left out of this stack to keep it minimal.

## Out of scope

TLS/secrets management, multi-replica, SAML/LDAP, CI wiring. Everything
here is local-dev only — committed secrets are intentional.

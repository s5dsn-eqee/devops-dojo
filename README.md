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
./scripts/setup-domains.sh    # once per fresh DB: domains, demo tables, memberships
./scripts/smoke-test.sh       # <10s, no browser
```

Then open <http://localhost:8585> — you are redirected to Keycloak's login
page. **Type an OpenMetadata user there, e.g. `alice` / `alice-pass`** —
NOT `admin`/`admin` (that's the Keycloak *admin console* account, it is not
a realm user and cannot log into OpenMetadata).

Users (all `emailVerified`, non-temporary passwords, defined in
`keycloak/realm-export.json`):

| user | password | email | access |
|---|---|---|---|
| `alice` | `alice-pass` | alice@example.com | OM admin — sees everything |
| `bob` | `bob-pass` | bob@example.com | ASPEN domain only |
| `carol` | `carol-pass` | carol@other.org | SALESFORCE domain only (also the wrong-email-domain test) |
| `dave` | `dave-pass` | dave@example.com | none — valid Keycloak login, never provisioned in OM |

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
- `dave` → valid Keycloak token, but OM answers 404 (never provisioned,
  self-signup off) and rejects his attempt to create himself
- `alice`/`bob` → carry the OM roles their Keycloak groups grant
  (DataConsumer; bob also DataSteward)
- with `ENFORCE_PRINCIPAL_DOMAIN=true` exported: `carol` → rejected

From-cold reproducibility: `docker compose down -v && docker compose up -d`
gives a green run again — named volumes only, no bind-mounted state.

## Group-based access, enforced on the OpenMetadata side

Keycloak authenticates anyone in the realm; **what a user may do inside
OpenMetadata** is driven by their Keycloak group memberships. Three pieces,
all of which must line up:

1. **Keycloak realm roles named exactly like OM roles** (`DataConsumer`,
   `DataSteward`) — with `useRolesFromProvider`, OM matches claim values to
   its own Role entities **by name**. Groups grant the roles:
   `openmetadata-users` → DataConsumer (alice, bob, carol),
   `openmetadata-stewards` → DataSteward (bob). dave is in neither.
2. **A protocol mapper on the `open-metadata` client** copies the user's
   realm roles into a top-level `roles` claim **in the id_token**. Two
   defaults to fight: Keycloak normally puts roles only in the
   *access_token*, and under `realm_access.roles` — but OM reads the
   *id_token* and the claim name `roles` is **hard-coded**.
3. **`AUTHORIZER_USE_ROLES_FROM_PROVIDER=true`** on the OM server: on
   *every* login OM re-syncs the user's assigned roles from the claim.
   Change someone's groups in Keycloak and their OM permissions follow at
   their next login. Names that match no OM role are ignored (the claim
   also carries Keycloak plumbing like `default-roles-omd`).

Roles gate **capabilities**, not the login — Keycloak still authenticates
any realm user. The OM-side *login* gate is
`AUTHENTICATION_ENABLE_SELF_SIGNUP=false`: OM refuses anyone without an
existing user row. Admin principals (alice) are auto-created at startup;
everyone else is provisioned by an admin (`POST /api/v1/users` — the smoke
test does exactly this for bob). dave holds a perfectly valid token and
still can't in: `loggedInUser` 404s and his attempt to create himself is
rejected. So the two OM-side filters split cleanly: **existence of the OM
user = may log in; Keycloak groups = what they may do once in.**

The alternative place for the login gate is the IdP itself: a per-client
authentication flow override with *Condition - user role* + *Deny Access*,
so non-members never receive a token at all. Two import gotchas if you go
there: flow binding overrides import by flow **ID**, not alias; and the
condition's config key is `condUserRole` — the wrong key fails silently
open. Both layers compose.

With a real LDAP/AD behind Keycloak (user federation), an LDAP group
mapper feeds the same realm roles and this whole chain keeps working
unchanged.

## Domains: "each group sees only its databases"

`scripts/setup-domains.sh` builds the demo (idempotent; rerun any time):
domains **ASPEN** and **SALESFORCE**, a dummy database service in each with
a couple of tables, plus `dojo-scratch` with **no** domain as a control.
The access matrix (all asserted by the smoke test):

| | ASPEN tables | SALESFORCE tables | domain-less tables |
|---|---|---|---|
| alice (admin) | ✅ | ✅ | ✅ |
| bob | ✅ | ❌ 403 | ✅ |
| carol | ❌ 403 | ✅ | ✅ |
| dave | — cannot log in at all — |||

How the pieces map:

- **Assets → domains**: the domain is assigned ONCE, on the database
  *service*; schemas and tables inherit it (`inherited: true`). No tags —
  policy conditions like `matchAnyTag` see only directly-assigned tags
  (no inheritance), which is why tag-based access control doesn't scale
  here.
- **Restriction = built-in `DomainOnlyAccessRole`**: its policy is just
  `allow all if hasDomain()` / `deny all if !hasDomain()`. The **deny wins
  over the user's other roles** (bob keeps DataConsumer's ViewAll and
  still gets 403 cross-domain).
- **Who gets the role**: Keycloak groups `aspen-users` / `salesforce-users`
  grant realm role `DomainOnlyAccessRole` → arrives via the `roles` claim
  like everything else.
- **Which domain a user belongs to**: user's domain *membership* in OM
  (`setup-domains.sh` PATCHes bob → ASPEN, carol → SALESFORCE). This is
  the one link the token cannot carry — it's part of admin provisioning.
- **Domain-less assets are commons**: `hasDomain()` passes when the asset
  has no domain, so domain-restricted users see them (verified with
  `dojo-scratch`). Discipline: every real data source gets a domain.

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

## Auditing: what the backend tracks (and what it doesn't)

OpenMetadata's MySQL keeps two useful trails, readable straight from the
container. **Change activities** — every entity create/update/delete with
author, timestamp, and a JSON diff (`change_event` table; audit-grade):

```sh
docker exec omd-mysql mysql -uroot -ppassword openmetadata_db -e "SELECT FROM_UNIXTIME(eventTime/1000) AS at, userName, eventType, entityType, JSON_UNQUOTE(JSON_EXTRACT(json,'\$.entityFullyQualifiedName')) AS entity FROM change_event ORDER BY eventTime DESC LIMIT 10;" 2>/dev/null
```

**Last login per user** (`user_entity.lastLoginTime`; informational only —
a single timestamp, no history, and not reliably updated on every auth
path, so NULL does NOT mean "never logged in"):

```sh
docker exec omd-mysql mysql -uroot -ppassword openmetadata_db -e "SELECT name, FROM_UNIXTIME(JSON_EXTRACT(json,'\$.lastLoginTime')/1000) AS last_login FROM user_entity WHERE JSON_EXTRACT(json,'\$.isBot') IS NULL OR JSON_EXTRACT(json,'\$.isBot') = false ORDER BY last_login IS NULL, last_login DESC;" 2>/dev/null
```

Not tracked by OM: login *history* (enable Keycloak's event log —
`eventsEnabled`/`adminEventsEnabled` on the realm — for that; the IdP sees
every attempt, including ones OM rejects) and *read* access (nothing
records who viewed which table — OSS limitation, no setting to turn it
on). For dashboards/SIEM prefer the API over SQL — same data, stable
across upgrades: `GET /api/v1/events` (change events),
`GET /api/v1/<entity>/name/<fqn>/versions` (per-entity history).

## Landmines (kept here so nobody re-learns them)

- **The database shadows your env vars for security config.** On first boot
  OM copies `authenticationConfiguration`/`authorizerConfiguration` into
  `openmetadata_settings` and from then on **reads the DB copy, ignoring
  env/YAML changes silently** (upstream issue
  [#31786](https://github.com/open-metadata/OpenMetadata/issues/31786)).
  Symptom here: `AUTHORIZER_USE_ROLES_FROM_PROVIDER=true` set, claim
  present in the token, no errors — roles stayed empty, because the July
  MySQL volume held `useRolesFromProvider: false`. Fix: delete those two
  rows and restart the server (re-seeds from env):
  `docker exec omd-mysql mysql -uroot -ppassword openmetadata_db -e
  "DELETE FROM openmetadata_settings WHERE configType IN
  ('authorizerConfiguration','authenticationConfiguration');"` —
  (`openmetadata-ops.sh remove-security-config` is the official reset, but
  threw `NoSuchElementException` on 1.11.7). Or `docker compose down -v`
  if you don't mind losing OM data.

- **`AUTHENTICATION_AUTHORITY` is the realm root**
  (`http://localhost:8080/realms/omd`), *not* the
  `/protocol/openid-connect/auth` path.
- **`AUTHENTICATION_PUBLIC_KEYS` carries two URLs**: Keycloak's JWKS *and*
  OpenMetadata's own (`http://localhost:8585/api/v1/system/config/jwks`).
  Drop the second and ingestion-bot tokens stop validating while UI login
  still looks fine.
- **Self-signup off = logins fail with a bare 404, not an error message.**
  `AUTHENTICATION_ENABLE_SELF_SIGNUP=false` is deliberate here (it IS the
  OM-side login gate), but know the symptom: an unprovisioned user's login
  just 404s on `loggedInUser` — nothing in the UI says "ask an admin to
  provision you". If "new users can't log in" ever surfaces as a bug
  report, check provisioning before touching OIDC config.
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

#!/usr/bin/env bash
# Smoke test: password-grant id_tokens from Keycloak, hit the OpenMetadata
# API with them. No browser, no jq. Target runtime: well under 10s.
set -euo pipefail

KC_URL="${KC_URL:-http://localhost:8080}"
OM_URL="${OM_URL:-http://localhost:8585}"
REALM="${REALM:-omd}"
CLIENT_ID="${CLIENT_ID:-open-metadata}"
CLIENT_SECRET="${OIDC_CLIENT_SECRET:-local-secret}"
ALICE_PASSWORD="${ALICE_PASSWORD:-alice-pass}"
BOB_PASSWORD="${BOB_PASSWORD:-bob-pass}"
CAROL_PASSWORD="${CAROL_PASSWORD:-carol-pass}"
DAVE_PASSWORD="${DAVE_PASSWORD:-dave-pass}"

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

# Get an id_token straight from Keycloak's token endpoint with a username
# and password ("direct access grant" / password grant). This skips the
# browser redirect dance — handy for tests, disabled in serious production
# realms. Two things a browser flow would also give you:
#   - id_token (who you are)  <- OpenMetadata authenticates with THIS
#   - access_token (API pass) <- not what OM wants; easy to grab by mistake
# scope=openid is what makes Keycloak include an id_token in the response.
id_token() {
  local user="$1" pass="$2"
  curl -sf -X POST "$KC_URL/realms/$REALM/protocol/openid-connect/token" \
    -d grant_type=password \
    -d client_id="$CLIENT_ID" \
    -d client_secret="$CLIENT_SECRET" \
    -d username="$user" \
    -d password="$pass" \
    -d 'scope=openid email profile' |
    sed -n 's/.*"id_token":"\([^"]*\)".*/\1/p'
}

logged_in_user() {
  # Prints "<http_code> <body>" on one line.
  local token="$1"
  local out
  out=$(curl -s -w '\n%{http_code}' "$OM_URL/api/v1/users/loggedInUser" \
    -H "Authorization: Bearer $token")
  echo "$(echo "$out" | tail -n1) $(echo "$out" | sed '$d' | tr -d '\n')"
}

# Self-signup is DISABLED (AUTHENTICATION_ENABLE_SELF_SIGNUP=false): a
# valid Keycloak token is not enough — OM only accepts users that already
# have a user row. Admin principals (alice) are auto-created at startup;
# everyone else must be provisioned BY AN ADMIN. Mirror that here: on 404,
# create the user with ALICE's token, then retry. A user provisioning
# THEMSELVES with their own token would be rejected — that's the gate
# (dave proves it below).
login_with_provision() {
  local token="$1" name="$2" email="$3"
  local resp code
  resp=$(logged_in_user "$token")
  code=${resp%% *}
  if [ "$code" = "404" ]; then
    curl -s -o /dev/null -X POST "$OM_URL/api/v1/users" \
      -H "Authorization: Bearer $ALICE_TOKEN" -H 'Content-Type: application/json' \
      -d "{\"name\":\"$name\",\"email\":\"$email\",\"displayName\":\"$name\"}"
    resp=$(logged_in_user "$token")
  fi
  echo "$resp"
}

# Extract just the "roles" array (direct role assignments) from the user
# entity. Deliberately NOT a bare grep over the whole body: the response
# also carries "inheritedRoles" (team defaults), which would
# false-positive. Role objects nest no brackets, so [^]]* is safe here.
user_roles() {
  local token="$1"
  curl -s "$OM_URL/api/v1/users/loggedInUser?fields=roles" \
    -H "Authorization: Bearer $token" | grep -o '"roles":\[[^]]*\]' || true
}

echo "== alice (admin) =="
ALICE_TOKEN=$(id_token alice "$ALICE_PASSWORD")
[ -n "$ALICE_TOKEN" ] && ok "got id_token" || fail "no id_token from Keycloak"
RESP=$(login_with_provision "$ALICE_TOKEN" alice alice@example.com)
CODE=${RESP%% *}; BODY=${RESP#* }
[ "$CODE" = "200" ] && ok "loggedInUser -> 200" || fail "loggedInUser -> $CODE (want 200)"
echo "$BODY" | grep -q '"email":"alice@example.com"' && ok "email matches" || fail "email mismatch: $BODY"
echo "$BODY" | grep -q '"isAdmin":true' && ok "is admin" || fail "alice is not admin: $BODY"
# Group -> role mapping: alice is in openmetadata-users, so her id_token's
# "roles" claim carries DataConsumer, and OM assigned her that Role entity.
ROLES=$(user_roles "$ALICE_TOKEN")
echo "$ROLES" | grep -q 'DataConsumer' && ok "has DataConsumer (via openmetadata-users group)" ||
  fail "DataConsumer missing: $ROLES"

echo "== bob (regular) =="
BOB_TOKEN=$(id_token bob "$BOB_PASSWORD")
[ -n "$BOB_TOKEN" ] && ok "got id_token" || fail "no id_token from Keycloak"
RESP=$(login_with_provision "$BOB_TOKEN" bob bob@example.com)
CODE=${RESP%% *}; BODY=${RESP#* }
[ "$CODE" = "200" ] && ok "loggedInUser -> 200" || fail "loggedInUser -> $CODE (want 200)"
echo "$BODY" | grep -q '"email":"bob@example.com"' && ok "email matches" || fail "email mismatch: $BODY"
echo "$BODY" | grep -q '"isAdmin":true' && fail "bob must NOT be admin: $BODY" || ok "not admin"
# bob is in BOTH groups -> both roles.
ROLES=$(user_roles "$BOB_TOKEN")
echo "$ROLES" | grep -q 'DataConsumer' && ok "has DataConsumer" || fail "DataConsumer missing: $ROLES"
echo "$ROLES" | grep -q 'DataSteward' && ok "has DataSteward (via openmetadata-stewards group)" ||
  fail "DataSteward missing: $ROLES"

# Every API call carries the JWT as a Bearer header; OpenMetadata verifies
# the signature against Keycloak's JWKS and the iss claim against
# AUTHENTICATION_AUTHORITY on EVERY request. No token / bad token -> 401.
echo "== negative: no token =="
CODE=$(curl -s -o /dev/null -w '%{http_code}' "$OM_URL/api/v1/users/loggedInUser")
[ "$CODE" = "401" ] && ok "no token -> 401" || fail "no token -> $CODE (want 401)"

echo "== negative: garbage token =="
CODE=$(curl -s -o /dev/null -w '%{http_code}' "$OM_URL/api/v1/users/loggedInUser" \
  -H "Authorization: Bearer not.a.jwt")
[ "$CODE" = "401" ] && ok "garbage token -> 401" || fail "garbage token -> $CODE (want 401)"

# The OM-side login gate: dave authenticates at Keycloak (the token is
# real), but self-signup is off and no admin ever provisioned him — OM has
# no user row for him, so every API call 404s, and his attempt to create
# HIMSELF is rejected. A token is identity, not an account.
echo "== dave (valid Keycloak token, never provisioned in OM) =="
DAVE_TOKEN=$(id_token dave "$DAVE_PASSWORD")
[ -n "$DAVE_TOKEN" ] && ok "got id_token (Keycloak authenticates any realm user)" ||
  fail "no id_token from Keycloak"
RESP=$(logged_in_user "$DAVE_TOKEN")
CODE=${RESP%% *}
[ "$CODE" = "404" ] && ok "loggedInUser -> 404 (no user row, self-signup off)" ||
  fail "loggedInUser -> $CODE (want 404)"
SIGNUP_CODE=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$OM_URL/api/v1/users" \
  -H "Authorization: Bearer $DAVE_TOKEN" -H 'Content-Type: application/json' \
  -d '{"name":"dave","email":"dave@example.com","displayName":"dave"}')
case "$SIGNUP_CODE" in
  401 | 403) ok "self-provisioning rejected -> $SIGNUP_CODE" ;;
  *) fail "self-provisioning -> $SIGNUP_CODE (want 401/403)" ;;
esac

# --- Domain-based access matrix (needs scripts/setup-domains.sh once) -----
# alice: admin -> sees everything (admins bypass policies).
# bob:   DomainOnlyAccessRole (from Keycloak group aspen-users) + member of
#        domain ASPEN (set by setup-domains.sh) -> ASPEN only.
# carol: same via salesforce-users + SALESFORCE -> SALESFORCE only.
# notes: table WITHOUT a domain -> visible to everyone ("commons") — that's
#        hasDomain() semantics, so put every real source into a domain.
ASPEN_TABLE="aspen-db.aspen_core.public.customers"
SF_TABLE="salesforce-crm.crm.sfdc.accounts"
COMMONS_TABLE="dojo-scratch.misc.stuff.notes"

table_code() { # <token> <table fqn> -> http code
  curl -s -o /dev/null -w '%{http_code}' "$OM_URL/api/v1/tables/name/$2" \
    -H "Authorization: Bearer $1"
}
expect_table() { # <label> <token> <fqn> <want>
  local code
  code=$(table_code "$2" "$3")
  [ "$code" = "$4" ] && ok "$1 -> $code" || fail "$1 -> $code (want $4)"
}

DOMAINS_READY=$(curl -s -o /dev/null -w '%{http_code}' \
  "$OM_URL/api/v1/domains/name/ASPEN" -H "Authorization: Bearer $ALICE_TOKEN")
if [ "$DOMAINS_READY" != "200" ]; then
  echo "== domain access matrix: SKIPPED (run scripts/setup-domains.sh first) =="
else
  echo "== domain access matrix: alice (admin, no domain restriction) =="
  expect_table "alice ASPEN table" "$ALICE_TOKEN" "$ASPEN_TABLE" 200
  expect_table "alice SALESFORCE table" "$ALICE_TOKEN" "$SF_TABLE" 200
  expect_table "alice commons table" "$ALICE_TOKEN" "$COMMONS_TABLE" 200

  echo "== domain access matrix: bob (ASPEN only) =="
  ROLES=$(user_roles "$BOB_TOKEN")
  echo "$ROLES" | grep -q 'DomainOnlyAccessRole' &&
    ok "has DomainOnlyAccessRole (via aspen-users group)" ||
    fail "DomainOnlyAccessRole missing: $ROLES"
  expect_table "bob ASPEN table" "$BOB_TOKEN" "$ASPEN_TABLE" 200
  expect_table "bob SALESFORCE table" "$BOB_TOKEN" "$SF_TABLE" 403
  expect_table "bob commons table" "$BOB_TOKEN" "$COMMONS_TABLE" 200

  # carol can only log in while domain enforcement is off (other.org email).
  if [ "${ENFORCE_PRINCIPAL_DOMAIN:-false}" != "true" ]; then
    echo "== domain access matrix: carol (SALESFORCE only) =="
    CAROL_TOKEN=$(id_token carol "$CAROL_PASSWORD")
    RESP=$(logged_in_user "$CAROL_TOKEN") # first call also resyncs her roles
    CODE=${RESP%% *}
    [ "$CODE" = "200" ] && ok "loggedInUser -> 200" ||
      fail "loggedInUser -> $CODE (want 200; was setup-domains.sh run?)"
    ROLES=$(user_roles "$CAROL_TOKEN")
    echo "$ROLES" | grep -q 'DomainOnlyAccessRole' &&
      ok "has DomainOnlyAccessRole (via salesforce-users group)" ||
      fail "DomainOnlyAccessRole missing: $ROLES"
    expect_table "carol ASPEN table" "$CAROL_TOKEN" "$ASPEN_TABLE" 403
    expect_table "carol SALESFORCE table" "$CAROL_TOKEN" "$SF_TABLE" 200
  fi
fi

# Optional: prove wrong-domain rejection once ENFORCE_PRINCIPAL_DOMAIN=true.
if [ "${ENFORCE_PRINCIPAL_DOMAIN:-false}" = "true" ]; then
  echo "== carol (wrong domain, enforcement on) =="
  CAROL_TOKEN=$(id_token carol "$CAROL_PASSWORD")
  RESP=$(login_with_provision "$CAROL_TOKEN" carol carol@other.org)
  CODE=${RESP%% *}
  case "$CODE" in
    401 | 403) ok "carol rejected -> $CODE" ;;
    *) fail "carol -> $CODE (want 401/403)" ;;
  esac
fi

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]

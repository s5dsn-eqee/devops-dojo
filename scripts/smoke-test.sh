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

# First SSO login of a brand-new user 404s on loggedInUser: the token is
# valid (Keycloak vouched for the user) but OpenMetadata has no user row
# yet. The UI then registers the user via POST /api/v1/users — allowed for
# the token's own identity because AUTHENTICATION_ENABLE_SELF_SIGNUP=true —
# and retries. Mirror that here. (/api/v1/users/signup is the basic-auth
# registration endpoint; it is NOT the SSO path.)
login_with_signup() {
  local token="$1" name="$2" email="$3"
  local resp code
  resp=$(logged_in_user "$token")
  code=${resp%% *}
  if [ "$code" = "404" ]; then
    curl -s -o /dev/null -X POST "$OM_URL/api/v1/users" \
      -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
      -d "{\"name\":\"$name\",\"email\":\"$email\",\"displayName\":\"$name\"}"
    resp=$(logged_in_user "$token")
  fi
  echo "$resp"
}

echo "== alice (admin) =="
ALICE_TOKEN=$(id_token alice "$ALICE_PASSWORD")
[ -n "$ALICE_TOKEN" ] && ok "got id_token" || fail "no id_token from Keycloak"
RESP=$(login_with_signup "$ALICE_TOKEN" alice alice@example.com)
CODE=${RESP%% *}; BODY=${RESP#* }
[ "$CODE" = "200" ] && ok "loggedInUser -> 200" || fail "loggedInUser -> $CODE (want 200)"
echo "$BODY" | grep -q '"email":"alice@example.com"' && ok "email matches" || fail "email mismatch: $BODY"
echo "$BODY" | grep -q '"isAdmin":true' && ok "is admin" || fail "alice is not admin: $BODY"

echo "== bob (regular) =="
BOB_TOKEN=$(id_token bob "$BOB_PASSWORD")
[ -n "$BOB_TOKEN" ] && ok "got id_token" || fail "no id_token from Keycloak"
RESP=$(login_with_signup "$BOB_TOKEN" bob bob@example.com)
CODE=${RESP%% *}; BODY=${RESP#* }
[ "$CODE" = "200" ] && ok "loggedInUser -> 200" || fail "loggedInUser -> $CODE (want 200)"
echo "$BODY" | grep -q '"email":"bob@example.com"' && ok "email matches" || fail "email mismatch: $BODY"
echo "$BODY" | grep -q '"isAdmin":true' && fail "bob must NOT be admin: $BODY" || ok "not admin"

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

# Optional: prove wrong-domain rejection once ENFORCE_PRINCIPAL_DOMAIN=true.
if [ "${ENFORCE_PRINCIPAL_DOMAIN:-false}" = "true" ]; then
  echo "== carol (wrong domain, enforcement on) =="
  CAROL_TOKEN=$(id_token carol "$CAROL_PASSWORD")
  RESP=$(login_with_signup "$CAROL_TOKEN" carol carol@other.org)
  CODE=${RESP%% *}
  case "$CODE" in
    401 | 403) ok "carol rejected -> $CODE" ;;
    *) fail "carol -> $CODE (want 401/403)" ;;
  esac
fi

echo
echo "passed=$PASS failed=$FAIL"
[ "$FAIL" -eq 0 ]

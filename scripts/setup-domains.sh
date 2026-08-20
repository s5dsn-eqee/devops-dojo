#!/usr/bin/env bash
# Domain-based access demo: everything OM-side that a fresh stack needs
# AFTER `docker compose up -d`. Idempotent — every write is a PUT
# (create-or-update) or a PATCH that re-applies the same value.
#
# What it builds:
#   Domains:  ASPEN, SALESFORCE
#   Assets:   aspen-db (Postgres, dummy) -> aspen_core.public.{customers,transactions}
#             salesforce-crm (MySQL, dummy) -> crm.sfdc.{accounts,opportunities}
#             dojo-scratch (no domain!) -> misc.stuff.notes  <- the "commons"
#             control: proves domain-less assets stay visible to everyone
#   Domain assigned at the SERVICE level only — schemas/tables INHERIT it.
#   Users:    carol provisioned (self-signup is off; an admin must create
#             non-admin users), bob -> member of ASPEN, carol -> SALESFORCE.
#
# The corresponding ROLE (DomainOnlyAccessRole) is NOT set here: it comes
# from Keycloak groups (aspen-users / salesforce-users) via the roles
# claim, like every other role. Domain MEMBERSHIP is the one thing the
# token cannot carry — that's why it lives in this provisioning script.
set -euo pipefail

KC_URL="${KC_URL:-http://localhost:8080}"
OM_URL="${OM_URL:-http://localhost:8585}"
OM="$OM_URL/api/v1"
CLIENT_SECRET="${OIDC_CLIENT_SECRET:-local-secret}"
ALICE_PASSWORD="${ALICE_PASSWORD:-alice-pass}"

TOK=$(curl -sf "$KC_URL/realms/omd/protocol/openid-connect/token" \
  -d grant_type=password -d client_id=open-metadata -d client_secret="$CLIENT_SECRET" \
  -d username=alice -d password="$ALICE_PASSWORD" -d 'scope=openid email profile' |
  sed -n 's/.*"id_token":"\([^"]*\)".*/\1/p')
auth=(-H "Authorization: Bearer $TOK" -H 'Content-Type: application/json')
pauth=(-H "Authorization: Bearer $TOK" -H 'Content-Type: application/json-patch+json')

put() { # put <path> <json>
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$OM/$1" "${auth[@]}" -d "$2")
  case "$code" in 200 | 201) echo "  PUT $1 -> $code" ;; *) echo "  PUT $1 -> $code (FAILED)"; exit 1 ;; esac
}

id_of() { curl -s "$OM/$1" "${auth[@]}" | sed -n 's/.*"id":"\([0-9a-f-]\{36\}\)".*/\1/p' | head -1; }

echo "== domains =="
put domains '{"name":"ASPEN","displayName":"ASPEN","description":"Aspen core banking data","domainType":"Source-aligned"}'
put domains '{"name":"SALESFORCE","displayName":"SALESFORCE","description":"Salesforce CRM data","domainType":"Source-aligned"}'
ASPEN_ID=$(id_of domains/name/ASPEN)
SF_ID=$(id_of domains/name/SALESFORCE)

echo "== database services (dummy connections, never ingested) =="
put services/databaseServices '{"name":"aspen-db","serviceType":"Postgres","description":"Aspen core banking DB (dummy)","connection":{"config":{"type":"Postgres","username":"dojo","authType":{"password":"dojo-pass"},"hostPort":"aspen.internal:5432","database":"aspen_core"}}}'
put services/databaseServices '{"name":"salesforce-crm","serviceType":"Mysql","description":"Salesforce CRM replica (dummy)","connection":{"config":{"type":"Mysql","username":"dojo","authType":{"password":"dojo-pass"},"hostPort":"salesforce.internal:3306"}}}'
put services/databaseServices '{"name":"dojo-scratch","serviceType":"Mysql","description":"Deliberately WITHOUT a domain: proves domain-less assets are visible to everyone","connection":{"config":{"type":"Mysql","username":"dojo","authType":{"password":"dojo-pass"},"hostPort":"scratch.internal:3306"}}}'

echo "== assign domains at the service level (children inherit) =="
for pair in "aspen-db:$ASPEN_ID" "salesforce-crm:$SF_ID"; do
  svc=${pair%%:*} dom=${pair##*:}
  SID=$(id_of "services/databaseServices/name/$svc")
  curl -s -o /dev/null -w "  PATCH $svc domains -> %{http_code}\n" \
    -X PATCH "$OM/services/databaseServices/$SID" "${pauth[@]}" \
    -d "[{\"op\":\"add\",\"path\":\"/domains\",\"value\":[{\"id\":\"$dom\",\"type\":\"domain\"}]}]"
done

echo "== databases / schemas / tables =="
put databases '{"name":"aspen_core","service":"aspen-db","description":"Core banking database"}'
put databaseSchemas '{"name":"public","database":"aspen-db.aspen_core"}'
put tables '{"name":"customers","databaseSchema":"aspen-db.aspen_core.public","description":"Bank customers","columns":[{"name":"id","dataType":"BIGINT"},{"name":"full_name","dataType":"VARCHAR","dataLength":255},{"name":"iban","dataType":"VARCHAR","dataLength":34}]}'
put tables '{"name":"transactions","databaseSchema":"aspen-db.aspen_core.public","description":"Account transactions","columns":[{"name":"id","dataType":"BIGINT"},{"name":"customer_id","dataType":"BIGINT"},{"name":"amount","dataType":"DECIMAL"},{"name":"posted_at","dataType":"TIMESTAMP"}]}'
put databases '{"name":"crm","service":"salesforce-crm","description":"CRM database"}'
put databaseSchemas '{"name":"sfdc","database":"salesforce-crm.crm"}'
put tables '{"name":"accounts","databaseSchema":"salesforce-crm.crm.sfdc","description":"CRM accounts","columns":[{"name":"id","dataType":"VARCHAR","dataLength":18},{"name":"name","dataType":"VARCHAR","dataLength":255},{"name":"owner","dataType":"VARCHAR","dataLength":80}]}'
put tables '{"name":"opportunities","databaseSchema":"salesforce-crm.crm.sfdc","description":"CRM opportunities","columns":[{"name":"id","dataType":"VARCHAR","dataLength":18},{"name":"account_id","dataType":"VARCHAR","dataLength":18},{"name":"stage","dataType":"VARCHAR","dataLength":40},{"name":"amount","dataType":"DECIMAL"}]}'
put databases '{"name":"misc","service":"dojo-scratch"}'
put databaseSchemas '{"name":"stuff","database":"dojo-scratch.misc"}'
put tables '{"name":"notes","databaseSchema":"dojo-scratch.misc.stuff","description":"Domain-less control table","columns":[{"name":"id","dataType":"BIGINT"}]}'

echo "== provision users (self-signup is off; admin creates them) =="
provision() { # provision <name> <email>
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' "$OM/users/name/$1" "${auth[@]}")
  if [ "$code" = "404" ]; then
    curl -s -o /dev/null -w "  create $1 -> %{http_code}\n" -X POST "$OM/users" "${auth[@]}" \
      -d "{\"name\":\"$1\",\"email\":\"$2\",\"displayName\":\"$1\"}"
  else
    echo "  $1 already exists"
  fi
}
provision bob bob@example.com
provision carol carol@other.org

echo "== domain membership: bob -> ASPEN, carol -> SALESFORCE =="
for pair in "bob:$ASPEN_ID" "carol:$SF_ID"; do
  u=${pair%%:*} dom=${pair##*:}
  UID_=$(id_of "users/name/$u")
  curl -s -o /dev/null -w "  PATCH $u domains -> %{http_code}\n" \
    -X PATCH "$OM/users/$UID_" "${pauth[@]}" \
    -d "[{\"op\":\"add\",\"path\":\"/domains\",\"value\":[{\"id\":\"$dom\",\"type\":\"domain\"}]}]"
done

echo "done."

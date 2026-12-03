#!/usr/bin/env bash
# Smoke tests for the EARLY allowed-regions stage of scripts/preflight.sh, using a
# fake `az` (no Azure access). Later stages find no service data, so every run ends
# early — what is asserted is what happens up to and including Step 0a.
#   bash scripts/tests/test-preflight-policy.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PREFLIGHT="$HERE/../preflight.sh"
export PATH="$HERE/fake-az:$PATH"
SUB="00000000-0000-0000-0000-000000000001"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export FAKE_AZ_LOCATIONS="$T/locations.json"
cat > "$FAKE_AZ_LOCATIONS" <<'JSON'
[{"name":"spaincentral","displayName":"Spain Central"},{"name":"uaenorth","displayName":"UAE North"},
 {"name":"swedencentral","displayName":"Sweden Central"},{"name":"westeurope","displayName":"West Europe"}]
JSON
pass=0; fail=0
ok()   { pass=$((pass+1)); echo "ok   - $1"; }
bad()  { fail=$((fail+1)); echo "FAIL - $1"; echo "$OUT" | sed 's/^/        /' | head -25; }
run()  { OUT="$(bash "$PREFLIGHT" --skip-gh "$@" 2>&1)"; RC=$?; OUT="$(echo "$OUT" | sed 's/\x1b\[[0-9;]*m//g')"; }

# restricted policy: the list is read BEFORE providers are registered
cat > "$T/list.json" <<JSON
[{"name":"sys:regionrestriction","displayName":"Allowed resource deployment regions","scope":"/subscriptions/$SUB",
  "parameters":{"allowedLocations":{"value":["spaincentral","uaenorth"]}}}]
JSON
export FAKE_AZ_LIST="$T/list.json"; unset FAKE_AZ_LIST_FAIL
run
echo "$OUT" | grep -q "allowed regions (policy): spaincentral,uaenorth" && ok "policy list is printed" || bad "policy list is printed"
a=$(echo "$OUT" | grep -n "Step 0a" | head -1 | cut -d: -f1); b=$(echo "$OUT" | grep -n "Step 0b" | head -1 | cut -d: -f1)
[ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] && ok "lookup runs before provider registration" || bad "lookup runs before provider registration"
echo "$OUT" | grep -q "swedencentral\|westeurope" && bad "no non-allowed region is mentioned" || ok "no non-allowed region is mentioned"
[ "$RC" -eq 2 ] && echo "$OUT" | grep -q "intersection of allowed + service regions is EMPTY" && ok "empty intersection stops (no recommendation)" || bad "empty intersection stops (no recommendation)"
echo "$OUT" | grep -q "RECOMMENDED LOCATION" && bad "never recommends here" || ok "never recommends here"

# lookup failure: refuse to suggest anything
FAKE_AZ_LIST_FAIL=1 run
[ "$RC" -eq 2 ] && echo "$OUT" | grep -q "refusing to suggest any region" && ok "unreadable policy -> stop" || bad "unreadable policy -> stop"
echo "$OUT" | grep -q "Step 0b" && bad "stops before provider registration" || ok "stops before provider registration"

# manual override when the lookup fails
FAKE_AZ_LIST_FAIL=1 run --allowed-regions Spain-Central,uaenorth
echo "$OUT" | grep -q "invalid\|not Azure regions" && ok "invalid override name is rejected" || bad "invalid override name is rejected"
FAKE_AZ_LIST_FAIL=1 run --allowed-regions spaincentral,uaenorth
echo "$OUT" | grep -q "allowed regions (manual override (--allowed-regions)): spaincentral,uaenorth" && ok "manual override is used and flagged unverified" || bad "manual override is used and flagged unverified"

# verified: no policy -> all regions
echo '[]' > "$T/list.json"; unset FAKE_AZ_LIST_FAIL
run
echo "$OUT" | grep -q "no enforced allowed-regions policy applies" && ok "no policy -> all regions allowed" || bad "no policy -> all regions allowed"

echo; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]

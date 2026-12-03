#!/usr/bin/env bash
# Unit tests for scripts/lib/policy-regions.sh (no Azure access: uses a fake `az`).
#   bash scripts/tests/test-policy-regions.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
warn() { :; }   # the library calls warn(); silence it here
# shellcheck source=../lib/policy-regions.sh
source "$HERE/../lib/policy-regions.sh"
export PATH="$HERE/fake-az:$PATH"

SUB="00000000-0000-0000-0000-000000000001"
SUBSCOPE="/subscriptions/$SUB"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
LOC="$T/locations.json"
cat > "$LOC" <<'JSON'
[{"name":"spaincentral","displayName":"Spain Central"},{"name":"polandcentral","displayName":"Poland Central"},
 {"name":"italynorth","displayName":"Italy North"},{"name":"centralindia","displayName":"Central India"},
 {"name":"uaenorth","displayName":"UAE North"},{"name":"swedencentral","displayName":"Sweden Central"},
 {"name":"westeurope","displayName":"West Europe"},{"name":"eastus2","displayName":"East US 2"}]
JSON

pass=0; fail=0
check() { # check <name> <expected-state> <expected-regions-csv>
  local got_regions; got_regions="$(paste -sd, "$ALLOWED")"
  if [ "$POLICY_STATE" = "$2" ] && [ "$got_regions" = "$3" ]; then pass=$((pass+1)); echo "ok   - $1"
  else fail=$((fail+1)); echo "FAIL - $1: state=$POLICY_STATE regions=[$got_regions] (want $2 [$3])"; fi
}
run() { # run <test-dir-name>   (uses $T/list.json)
  local d="$T/$1"; mkdir -p "$d"; FAKE_AZ_LIST="$T/list.json" lookup_allowed_regions "$SUB" "$d" "$LOC"
}
unset FAKE_AZ_LIST_FAIL FAKE_AZ_SHOW_DIR FAKE_AZ_NO_STRICT_FLAG

# 1. Azure-for-Students style: flat (new CLI) shape, Microsoft-managed assignment
cat > "$T/list.json" <<JSON
[{"name":"sys:regionrestriction","displayName":"Allowed resource deployment regions","scope":"$SUBSCOPE",
  "policyDefinitionId":"/providers/Microsoft.Authorization/policyDefinitions/b86dabb9-b578-4d7b-b842-3b45e95769a1",
  "enforcementMode":"Default",
  "parameters":{"allowedLocations":{"value":["spaincentral","polandcentral","italynorth","centralindia","uaenorth"]}}}]
JSON
run t1; check "students-style assignment" restricted "centralindia,italynorth,polandcentral,spaincentral,uaenorth"

# 2. nested .properties shape + display names are normalized to region names
cat > "$T/list.json" <<JSON
[{"name":"x","properties":{"displayName":"Allowed locations","scope":"$SUBSCOPE",
  "policyDefinitionId":"/providers/Microsoft.Authorization/policyDefinitions/e56962a6-4747-49cd-b67b-bf8b01975c4c",
  "parameters":{"listOfAllowedLocations":{"value":["Sweden Central","West Europe","global"]}}}}]
JSON
run t2; check "nested shape + display names + global dropped" restricted "swedencentral,westeurope"

# 3. two assignments -> intersection (resources list ∩ resource-group list)
cat > "$T/list.json" <<JSON
[{"name":"a","displayName":"Allowed locations","scope":"$SUBSCOPE","parameters":{"listOfAllowedLocations":{"value":["swedencentral","westeurope","eastus2"]}}},
 {"name":"b","displayName":"Allowed locations for resource groups","scope":"$SUBSCOPE","parameters":{"listOfAllowedLocations":{"value":["westeurope","eastus2","italynorth"]}}}]
JSON
run t3; check "intersection of two assignments" restricted "eastus2,westeurope"

# 4. no matching assignment -> verified 'none'
cat > "$T/list.json" <<JSON
[{"name":"other","displayName":"Require a tag on resources","scope":"$SUBSCOPE","parameters":{}}]
JSON
run t4; check "no allowed-locations assignment" none ""

# 5. DoNotEnforce / Audit effect / notScopes -> not enforced
cat > "$T/list.json" <<JSON
[{"name":"a","displayName":"Allowed locations","scope":"$SUBSCOPE","enforcementMode":"DoNotEnforce","parameters":{"listOfAllowedLocations":{"value":["eastus2"]}}},
 {"name":"b","displayName":"Allowed locations","scope":"$SUBSCOPE","parameters":{"effect":{"value":"Audit"},"listOfAllowedLocations":{"value":["eastus2"]}}},
 {"name":"c","displayName":"Allowed locations","scope":"$SUBSCOPE","notScopes":["$SUBSCOPE"],"parameters":{"listOfAllowedLocations":{"value":["eastus2"]}}}]
JSON
run t5; check "DoNotEnforce, Audit and notScopes are ignored" none ""

# 6. resource-group-level assignment is ignored, management-group one applies
cat > "$T/list.json" <<JSON
[{"name":"rg","displayName":"Allowed locations","scope":"$SUBSCOPE/resourceGroups/foo","parameters":{"listOfAllowedLocations":{"value":["eastus2"]}}},
 {"name":"mg","displayName":"Allowed locations","scope":"/providers/Microsoft.Management/managementGroups/mg1","parameters":{"listOfAllowedLocations":{"value":["westeurope","swedencentral"]}}}]
JSON
run t6; check "RG scope ignored, management-group scope applied" restricted "swedencentral,westeurope"

# 7. parameters absent from the list output -> read via 'az policy assignment show'
mkdir -p "$T/show"
cat > "$T/list.json" <<JSON
[{"name":"sys:regionrestriction","displayName":"Allowed resource deployment regions","scope":"$SUBSCOPE"}]
JSON
cat > "$T/show/sys:regionrestriction.json" <<JSON
{"properties":{"parameters":{"allowedLocations":{"value":["spaincentral","uaenorth"]}}}}
JSON
FAKE_AZ_SHOW_DIR="$T/show" run t7; check "parameters read via show" restricted "spaincentral,uaenorth"

# 8. an assignment exists but its list cannot be read -> unknown (never 'all regions')
cat > "$T/list.json" <<JSON
[{"name":"sys:regionrestriction","displayName":"Allowed resource deployment regions","scope":"$SUBSCOPE"}]
JSON
run t8; check "unreadable list -> unknown" unknown ""

# 9. listing fails (no permission) -> unknown
FAKE_AZ_LIST_FAIL=1 run t9; check "list failure -> unknown" unknown ""

# 10. old CLI without --disable-scope-strict-match -> retried without the flag
cat > "$T/list.json" <<JSON
[{"name":"sys:regionrestriction","displayName":"Allowed resource deployment regions","scope":"$SUBSCOPE","parameters":{"allowedLocations":{"value":["uaenorth"]}}}]
JSON
FAKE_AZ_NO_STRICT_FLAG=1 run t10; check "old CLI fallback" restricted "uaenorth"

# 11. policy that denies everything (empty list) is 'restricted' with no region
cat > "$T/list.json" <<JSON
[{"name":"a","displayName":"Allowed locations","scope":"$SUBSCOPE","parameters":{"listOfAllowedLocations":{"value":[]}}}]
JSON
run t11; check "empty allowed list" restricted ""

echo; echo "$pass passed, $fail failed"; [ "$fail" -eq 0 ]

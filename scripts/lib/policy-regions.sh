# shellcheck shell=bash
# Allowed-regions lookup for scripts/preflight.sh (sourced; also unit-tested by
# scripts/tests/test-policy-regions.sh with a fake `az`).
#
# Azure for Students subscriptions carry a Microsoft-managed Azure Policy
# assignment ("Allowed resource deployment regions", assignment name
# 'sys:regionrestriction') that DENIES deployments outside a per-subscription
# list of ~5 regions. It is not described in the official docs (only in
# Microsoft Q&A / Tech Community posts), so this lookup is deliberately generic:
# it finds every enforced allowed-locations assignment that applies to the
# subscription and intersects their lists.
#
# lookup_allowed_regions <subscription-id> <tmpdir> <locations.json>
#   locations.json = `az account list-locations` ([{name, displayName}, ...]),
#   used to normalize display names ("Spain Central") to region names.
# Sets:
#   ALLOWED       file with the effective allowed region names, one per line
#   POLICY_STATE  restricted = policy list read (ALLOWED is authoritative)
#                 none       = verified: no enforced allowed-locations assignment
#                 unknown    = discovery FAILED -> callers must NOT recommend a region

# built-in policy definition GUIDs (matched case-insensitively at the end of the id):
#   e56962a6-...  Allowed locations
#   b86dabb9-...  Allowed resource deployment regions   (name used by Azure for Students)
#   e765b5de-...  Allowed locations for resource groups
POLICY_DEF_GUIDS='["e56962a6-4747-49cd-b67b-bf8b01975c4c","b86dabb9-b578-4d7b-b842-3b45e95769a1","e765b5de-1225-4ba3-bd56-1ac6695af988"]'

# prints one JSON object per applicable assignment: {name, locs: [..]|null}
_policy_candidates() { # $1 sub  $2 assignments.json  $3 locations.json
  jq -c --arg sub "/subscriptions/$1" --argjson guids "$POLICY_DEF_GUIDS" --slurpfile loc "$3" '
    def norm: ascii_downcase | gsub("[ _-]"; "");
    ($loc[0] | map({key: (.displayName // .name | norm), value: .name}) | from_entries) as $m
    | ($loc[0] | map(.name)) as $names
    | (if type == "array" then . else (.value // []) end)
    | map(. as $a | ($a.properties // $a) as $p
      | ($p.scope // $a.scope // "") as $scope
      | (($p.policyDefinitionId // $a.policyDefinitionId // "") | ascii_downcase) as $defid
      | (($p.displayName // $a.displayName // "")) as $dn
      | select(
          # applies to the subscription: the subscription itself or a parent (management group),
          # not a resource-group/resource child scope
          ($scope == $sub or ($scope | startswith($sub + "/") | not))
          # is an allowed-locations assignment
          and (any($guids[]; . as $g | $defid | endswith($g))
               or ($dn | test("allowed (resource deployment )?(regions|locations)"; "i")))
          # is enforced
          and (($p.enforcementMode // "Default") != "DoNotEnforce")
          and (($p.parameters.effect.value // "Deny") | ascii_downcase) == "deny"
          and (all(($p.notScopes // [])[]; . != $sub)))
      | {name: ($a.name // $p.name // ""),
         locs: (($p.parameters // {})
                | (.listOfAllowedLocations.value // .allowedLocations.value // .listOfAllowedLocation.value // null)
                | if . == null then null
                  else [.[] | tostring | . as $v | ($m[$v | norm] // ($v | norm))
                        | select(. != "global")] | unique end)})
    | .[]' "$2"
}

lookup_allowed_regions() {
  local sub="$1" tmpd="$2" locfile="$3"
  ALLOWED="$tmpd/allowed.txt"; : > "$ALLOWED"
  POLICY_STATE="unknown"
  local scope="/subscriptions/$sub" list="$tmpd/assignments.json" err="$tmpd/assignments.err"

  # --disable-scope-strict-match also returns assignments inherited from management
  # groups; older CLIs lack the flag -> retry without it (subscription scope only)
  if ! az policy assignment list --scope "$scope" --disable-scope-strict-match -o json > "$list" 2> "$err" \
     && ! az policy assignment list --scope "$scope" -o json > "$list" 2>> "$err"; then
    warn "could not list policy assignments: $(head -c 200 "$err")"
    return 0
  fi

  _policy_candidates "$sub" "$list" "$locfile" > "$tmpd/candidates.jsonl" 2> "$tmpd/candidates.err" || {
    warn "could not parse the policy assignments: $(head -c 200 "$tmpd/candidates.err")"
    return 0
  }

  # an assignment whose parameter values are not in the list output: read it with 'show'
  local n=0 unreadable=0 line name locs
  : > "$tmpd/lists.jsonl"
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    n=$((n + 1))
    locs="$(jq -c '.locs' <<< "$line")"
    if [ "$locs" = "null" ]; then
      name="$(jq -r '.name' <<< "$line")"
      locs="$(az policy assignment show --name "$name" --scope "$scope" -o json 2>/dev/null \
        | jq -c '(.properties // .) | (.parameters // {})
                 | (.listOfAllowedLocations.value // .allowedLocations.value // .listOfAllowedLocation.value // null)' 2>/dev/null)"
      [ -z "$locs" ] && locs="null"
    fi
    if [ "$locs" = "null" ]; then unreadable=1; else echo "$locs" >> "$tmpd/lists.jsonl"; fi
  done < "$tmpd/candidates.jsonl"

  if [ "$n" -eq 0 ]; then
    POLICY_STATE="none"      # verified: no enforced allowed-locations assignment applies
  elif [ "$unreadable" -eq 1 ]; then
    POLICY_STATE="unknown"   # an assignment exists but its list could not be read
  else
    # Azure enforces ALL matching assignments together -> the effective set is the INTERSECTION
    jq -rs 'reduce .[1:][] as $l (.[0]; map(select(. as $x | $l | index($x)))) | .[]' \
      "$tmpd/lists.jsonl" 2>/dev/null | sort -u > "$ALLOWED"
    POLICY_STATE="restricted"
  fi
  return 0
}

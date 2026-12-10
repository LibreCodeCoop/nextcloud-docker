#!/usr/bin/env bash
# Development image regression and publication policy. Stable images remain strict.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

fail() { printf '::error::%s\n' "$*" >&2; exit 1; }

# Fail closed if the scanner's report format changes or is incomplete.
findings() {
  jq -ce '
    def nonempty: type == "string" and length > 0;
    if .SchemaVersion != 2 or .ArtifactType != "container_image" or
       ((.Results | type) != "array") or (.Results | length) == 0
    then error("invalid Trivy image report")
    else .Results end |
    map(
      if (.Target | nonempty | not) or (.Class | nonempty | not) or
         (.Type | nonempty | not) or
         (.Vulnerabilities != null and (.Vulnerabilities | type) != "array")
      then error("invalid Trivy result")
      else . end |
      . as $r |
      [(.Vulnerabilities // [])[] |
        if ([.VulnerabilityID, .PkgName, .InstalledVersion, .Severity] |
            all(.[]; nonempty)) | not
        then error("invalid vulnerability")
        else {
          class: $r.Class,
          type: $r.Type,
          target: (if $r.Class == "os-pkgs" then "" else $r.Target end),
          id: .VulnerabilityID,
          package: .PkgName,
          path: (.PkgPath // ""),
          version: .InstalledVersion,
          severity: .Severity
        } end]
    ) | add | sort
  ' "$1"
}

scan() {
  local image=$1 platform=$2 report=$3 status=0 found count data
  shift 3
  case "$platform" in linux/amd64|linux/arm64) ;; *) fail "Unsupported architecture: $platform";; esac
  # 10 means findings; 11 means EOL. Scanner errors must remain hard failures.
  mkdir -p "$(dirname "$report")"
  rm -f "$report"
  "${TRIVY_BIN:-trivy}" image --config "$root/trivy.yaml" --platform "$platform" \
    --format json --output "$report" --exit-code 10 --exit-on-eol 11 \
    "$@" "$image" || status=$?
  case "$status" in 0|10) ;; *) fail "Trivy scan failed or detected EOL (exit $status)";; esac
  data=$(findings "$report") || fail "Invalid or missing Trivy report: $report"
  count=$(jq 'length' <<< "$data")
  found=false
  if (( count > 0 )); then found=true; fi
  if [[ "$found" == true && "$status" != 10 ]] || [[ "$found" == false && "$status" != 0 ]]; then
    fail "Trivy exit status does not match the report"
  fi
  printf 'has_findings=%s\n' "$found"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then printf 'has_findings=%s\n' "$found" >> "$GITHUB_OUTPUT"; fi
}

compare() {
  local base candidate new count
  base=$(findings "$1") || fail "Invalid or missing baseline report"
  candidate=$(findings "$2") || fail "Invalid or missing candidate report"
  # Compare as multisets; repeated vulnerable package occurrences count.
  new=$(jq -cn --argjson base "$base" --argjson candidate "$candidate" '
    ($base | group_by(.) | map({key:(.[0]|tojson),value:length}) | from_entries) as $counts |
    $candidate | group_by(.) | map(
      . as $group | ($counts[($group[0]|tojson)] // 0) as $prior |
      $group[$prior:]
    ) | add // []
  ')
  count=$(jq 'length' <<< "$new")
  if (( count > 0 )); then
    jq . <<< "$new"
    fail "Security regression: $count new or changed vulnerability occurrence(s)"
  fi
  count=$(jq 'length' <<< "$candidate")
  printf 'No security regression; %s pre-existing finding(s). Publication is evaluated separately.\n' "$count"
  if (( count > 0 )); then
    jq . <<< "$candidate"
    printf '::warning::%s pre-existing vulnerability occurrence(s) remain; master publication is subject to the separate publication policy.\n' "$count"
  fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '### Master PR security comparison\n\nNo new findings; %s pre-existing occurrence(s). Publication requires a clean scan or a reviewed, unexpired development exception.\n' "$count" >> "$GITHUB_STEP_SUMMARY"
  fi
}

publication() {
  local report=$1 policy=$2 data rejected count today
  data=$(findings "$report") || fail "Invalid or missing publication report"
  today=$(date -u +%F)
  rejected=$(jq -cn --argjson findings "$data" --arg today "$today" --slurpfile policy "$policy" '
    def nonempty: type == "string" and length > 0;
    if ($policy | length) != 1 or ($policy[0] | type) != "array"
    then error("invalid exception policy") else $policy[0] end |
    if all(.[];
      type == "object" and (.expires | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}$")) and
      (.issue | type == "number" and . > 0 and floor == .) and
      (.reason | nonempty) and
      (.finding | type == "object" and .severity == "HIGH" and
        ([.class,.type,.target,.id,.package,.version] | all(.[]; nonempty)) and
        (.path | type == "string")))
    then . else error("invalid exception entry") end |
    if (map(.finding) | length) != (map(.finding) | unique | length)
    then error("duplicate exception") else . end |
    map(select(.expires > $today) | .finding) as $allowed |
    $findings | group_by(.) | map(
      . as $group | if ($allowed | index($group[0])) != null then $group[1:] else $group end
    ) | add // []
  ') || fail "Invalid or missing development exception policy"
  count=$(jq 'length' <<< "$rejected")
  if (( count > 0 )); then
    jq . <<< "$rejected"
    fail "Publication blocked: $count finding(s) without an active reviewed exception"
  fi
  count=$(jq 'length' <<< "$data")
  if (( count > 0 )); then
    jq . <<< "$data"
    printf '::warning::Development publication with %s known finding(s); see reviewed exceptions and linked issues. Not for production.\n' "$count"
  fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf '### Master publication security policy\n\n%s known finding(s) covered by active exceptions. Full gate report retained; development only.\n' "$count" >> "$GITHUB_STEP_SUMMARY"
    if (( count > 0 )); then
      jq -r --argjson findings "$data" '.[] | select(.finding as $f | $findings | index($f) != null) | "- Issue #\(.issue), expires \(.expires) UTC: \(.finding.id) / \(.finding.package) \(.finding.version)"' "$policy" >> "$GITHUB_STEP_SUMMARY"
    fi
  fi
}

case "${1:-}" in
  scan)
    shift
    (( $# == 3 || $# == 4 )) || fail "Usage: $0 scan IMAGE PLATFORM REPORT [--skip-db-update]"
    if (( $# == 4 )); then [[ "$4" == --skip-db-update ]] || fail "Unexpected scan option"; fi
    scan "$@"
    ;;
  compare)
    shift
    (( $# == 2 )) || fail "Usage: $0 compare BASE_REPORT CANDIDATE_REPORT"
    compare "$@"
    ;;
  publication)
    shift
    (( $# == 2 )) || fail "Usage: $0 publication REPORT POLICY"
    publication "$@"
    ;;
  *) fail "Expected scan, compare or publication" ;;
esac

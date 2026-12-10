#!/usr/bin/env bats

setup() {
  unset GITHUB_OUTPUT GITHUB_STEP_SUMMARY
  repo_root="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  script="$repo_root/scripts/master-pr-security.sh"
  base="$BATS_TEST_TMPDIR/base.json"
  candidate="$BATS_TEST_TMPDIR/candidate.json"
  report='{"SchemaVersion":2,"ArtifactType":"container_image","Results":[{"Target":"usr/src/nextcloud/3rdparty/composer/installed.json","Class":"lang-pkgs","Type":"composer","Vulnerabilities":[{"VulnerabilityID":"CVE-TEST-1","PkgName":"symfony/http-foundation","InstalledVersion":"7.4.15","Severity":"HIGH"}]}]}'
  printf '%s\n' "$report" > "$base"
  cp "$base" "$candidate"
}

@test "an unchanged upstream finding does not fail PR regression validation" {
  run bash "$script" compare "$base" "$candidate"
  [ "$status" -eq 0 ]
  [[ "$output" == *"pre-existing"* ]]
}

@test "new vulnerability, severity, version or package occurrence fails validation" {
  for change in \
    '.Results[0].Vulnerabilities[0].VulnerabilityID = "CVE-TEST-2"' \
    '.Results[0].Vulnerabilities[0].Severity = "CRITICAL"' \
    '.Results[0].Vulnerabilities[0].InstalledVersion = "7.4.14"' \
    '.Results[0].Vulnerabilities += .Results[0].Vulnerabilities'; do
    jq "$change" "$base" > "$candidate"
    run bash "$script" compare "$base" "$candidate"
    [ "$status" -ne 0 ]
    [[ "$output" == *"regression"* ]]
  done
}

@test "removing a finding passes validation" {
  jq '.Results[0].Vulnerabilities = []' "$base" > "$candidate"
  run bash "$script" compare "$base" "$candidate"
  [ "$status" -eq 0 ]
}

@test "OS target image tag differences do not hide or create findings" {
  jq '.Results[0] |= (.Class = "os-pkgs" | .Type = "debian" | .Target = "scan/master-baseline:amd64 (debian 13)")' "$base" > "$BATS_TEST_TMPDIR/os.json"
  cp "$BATS_TEST_TMPDIR/os.json" "$base"
  jq '.Results[0].Target = "scan/master:amd64 (debian 13)"' "$base" > "$candidate"
  run bash "$script" compare "$base" "$candidate"
  [ "$status" -eq 0 ]
  jq '.Results[0].Type = "ubuntu"' "$base" > "$candidate"
  run bash "$script" compare "$base" "$candidate"
  [ "$status" -ne 0 ]
}

@test "missing or malformed reports fail closed" {
  for invalid in '{}' '{"SchemaVersion":2,"ArtifactType":"container_image","Results":[]}' '{"SchemaVersion":2,"ArtifactType":"container_image","Results":[{"Target":"x","Class":"lang-pkgs","Type":"composer","Vulnerabilities":[{}]}]}'; do
    printf '%s\n' "$invalid" > "$candidate"
    run bash "$script" compare "$base" "$candidate"
    [ "$status" -ne 0 ]
  done
}

mock_scan() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export TRIVY_BIN="$BATS_TEST_TMPDIR/bin/trivy"
  export MOCK_REPORT="$candidate"
  export MOCK_EXIT="$1"
  cat > "$TRIVY_BIN" <<'MOCK'
#!/usr/bin/env bash
set -eu
while (($#)); do
  case "$1" in
    --output) cp "$MOCK_REPORT" "$2"; shift ;;
  esac
  shift
done
exit "$MOCK_EXIT"
MOCK
  chmod +x "$TRIVY_BIN"
}

@test "scan distinguishes findings from scanner failure and EOL" {
  mock_scan 10
  run bash "$script" scan scan/master:amd64 linux/amd64 "$BATS_TEST_TMPDIR/scan.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"has_findings=true"* ]]
  for code in 1 11 127; do
    export MOCK_EXIT="$code"
    run bash "$script" scan scan/master:amd64 linux/amd64 "$BATS_TEST_TMPDIR/scan.json"
    [ "$status" -ne 0 ]
  done
}

@test "inconsistent exit status and report fail closed" {
  mock_scan 0
  run bash "$script" scan scan/master:amd64 linux/amd64 "$BATS_TEST_TMPDIR/scan.json"
  [ "$status" -ne 0 ]
  jq '.Results[0].Vulnerabilities = []' "$base" > "$candidate"
  run bash "$script" scan scan/master:amd64 linux/amd64 "$BATS_TEST_TMPDIR/scan.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"has_findings=false"* ]]
  export MOCK_EXIT=10
  run bash "$script" scan scan/master:amd64 linux/amd64 "$BATS_TEST_TMPDIR/scan.json"
  [ "$status" -ne 0 ]
}

@test "publication policy is separate from the PR regression scan" {
  workflow="$repo_root/.github/workflows/nextcloud-development.yml"
  grep -F "if: github.event_name != 'pull_request'" "$workflow"
  grep -F 'bash scripts/master-pr-security.sh publication trivy-results/publication.json .github/master-security-exceptions.json' "$workflow"
  grep -F 'ref: ${{ github.event.pull_request.base.sha }}' "$workflow"
  grep -F 'bash scripts/master-pr-security.sh compare' "$workflow"
  grep -F "if: github.ref == 'refs/heads/main' && github.event_name != 'pull_request'" "$workflow"
}

make_policy() {
  jq -n --arg expires "$1" '[{finding:{class:"lang-pkgs",type:"composer",target:"usr/src/nextcloud/3rdparty/composer/installed.json",id:"CVE-TEST-1",package:"symfony/http-foundation",path:"",version:"7.4.15",severity:"HIGH"},issue:108,reason:"Development only",expires:$expires}]' > "$BATS_TEST_TMPDIR/policy.json"
}

@test "publication allows exactly one unexpired HIGH exception and retains report" {
  make_policy 2099-01-01
  run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/policy.json"
  [ "$status" -eq 0 ]
  [[ "$output" == *"known finding"* ]]
  cmp "$base" "$candidate"
}

@test "publication rejects expired, different, critical and duplicate findings" {
  make_policy 2000-01-01
  run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/policy.json"
  [ "$status" -ne 0 ]
  make_policy 2099-01-01
  for change in '.Results[0].Vulnerabilities[0].InstalledVersion = "7.4.16"' '.Results[0].Vulnerabilities[0].Severity = "CRITICAL"' '.Results[0].Vulnerabilities += .Results[0].Vulnerabilities' '.Results[0].Target = "other.json"'; do
    jq "$change" "$base" > "$candidate"
    run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/policy.json"
    [ "$status" -ne 0 ]
  done
}

@test "publication rejects invalid or missing policy and malformed reports" {
  make_policy 2099-01-01
  run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/missing.json"
  [ "$status" -ne 0 ]
  for invalid in '{}' '[{}]'; do
    printf '%s\n' "$invalid" > "$BATS_TEST_TMPDIR/policy.json"
    run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/policy.json"
    [ "$status" -ne 0 ]
  done
  make_policy 2099-01-01
  printf '{}\n' > "$candidate"
  run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/policy.json"
  [ "$status" -ne 0 ]
}

@test "clean publication passes even after the exception expires" {
  make_policy 2000-01-01
  jq '.Results[0].Vulnerabilities = []' "$base" > "$candidate"
  run bash "$script" publication "$candidate" "$BATS_TEST_TMPDIR/policy.json"
  [ "$status" -eq 0 ]
}

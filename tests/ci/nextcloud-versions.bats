#!/usr/bin/env bats
# Offline regression tests for the official wiki and reviewed JSON format.
setup() {
  # Expected failures must not be reported in the summary of the real CI run.
  unset GITHUB_OUTPUT GITHUB_STEP_SUMMARY
  cd "$BATS_TEST_DIRNAME/../.."
  TEST_ROOT=$(mktemp -d)
  export TEST_ROOT
  mkdir -p "$TEST_ROOT/bin"
  export PATH="$TEST_ROOT/bin:$PATH"
  script=scripts/nextcloud-versions.sh
  inventory="$TEST_ROOT/versions.json"
}
teardown() {
  rm -rf "$TEST_ROOT"
}
discover_fixture() {
  bash "$script" discover --wiki-file "tests/fixtures/$1.md" \
    --today "$2" --skip-upstream-check --file "$inventory"
}
@test "historical 2023 maintained section parses three majors" {
  run discover_fixture 2023-maintained 2023-07-01
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.versions[].major] | join(",")' "$inventory")" = 25,26,27 ]
}
@test "historical 2024 maintained section parses two majors" {
  run discover_fixture 2024-maintained 2024-07-01
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.versions[].major] | join(",")' "$inventory")" = 28,29 ]
}
@test "historical 2025 supported section parses two majors" {
  run discover_fixture 2025-supported 2025-07-01
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.versions[].major] | join(",")' "$inventory")" = 30,31 ]
}
@test "current supported section extracts 33, 34 and 35, without 32" {
  run discover_fixture 2026-supported 2026-10-20
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.versions[].major] | join(",")' "$inventory")" = 33,34,35 ]
  [[ "$(jq -r '.versions[-1].image' "$inventory")" == nextcloud:35.0.2-fpm@sha256:* ]]
}
@test "historical EOL formatting variations do not change the supported majors" {
  run discover_fixture 2025-eol-structure 2025-10-27
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.versions[].major] | join(",")' "$inventory")" = 31,32 ]
}
@test "malformed wiki preserves the last approved manifest" {
  echo '{"untouched":true}' > "$inventory"
  run discover_fixture 2024-malformed 2024-10-24
  [ "$status" -ne 0 ]
  [[ "$output" == *'::error title=Nextcloud version discovery failed::'* ]]
  [ "$(cat "$inventory")" = '{"untouched":true}' ]
}
@test "upstream EOL overlap and unreleased versions fail closed" {
  run discover_fixture 2025-eol-overlap 2025-04-15
  [ "$status" -ne 0 ]
  [[ "$output" == *'both supported and EOL'* ]]
  run discover_fixture 2026-unreleased 2026-02-12
  [ "$status" -ne 0 ]
  [[ "$output" == *'invalid current release'* ]]
}
@test "renamed wiki heading fails instead of guessing" {
  sed 's/Currently supported versions/Upcoming releases/' \
    tests/fixtures/2026-supported.md > "$TEST_ROOT/broken.md"
  run bash "$script" discover --wiki-file "$TEST_ROOT/broken.md" \
    --skip-upstream-check --today 2026-10-20 --file "$inventory"
  [ "$status" -ne 0 ]
  [ ! -f "$inventory" ]
}
@test "EOL date and future release date prevent a proposal" {
  run discover_fixture 2026-supported 2027-10-01
  [ "$status" -ne 0 ]
  [[ "$output" == *EOL* ]]
  run discover_fixture 2026-supported 2026-02-01
  [ "$status" -ne 0 ]
  [[ "$output" == *EOL* || "$output" == *'in the future'* ]]
}
@test "matrix contains only approved and ordered releases" {
  discover_fixture 2026-supported 2026-10-20
  run bash "$script" matrix --file "$inventory" --today 2026-10-20 \
    --github-output "$TEST_ROOT/output"
  [ "$status" -eq 0 ]
  jq -e '.include | map(.tag) == ["33-fpm","34-fpm","35-fpm"]' \
    <(sed 's/^matrix=//' "$TEST_ROOT/output")
  jq -e '.include[-1].release == "35.0.2"' \
    <(sed 's/^matrix=//' "$TEST_ROOT/output")
}
@test "out-of-order and expired JSON is rejected" {
  discover_fixture 2026-supported 2026-10-20
  jq '.versions |= reverse' "$inventory" > "$TEST_ROOT/reversed.json"
  run bash "$script" matrix --file "$TEST_ROOT/reversed.json" --today 2026-10-20
  [ "$status" -ne 0 ]
  jq '.versions[0].eol = "2026-09"' "$inventory" > "$TEST_ROOT/expired.json"
  run bash "$script" matrix --file "$TEST_ROOT/expired.json" --today 2026-10-20
  [ "$status" -ne 0 ]
}

mock_upstream() {
  jq -n '["33.0.10","34.0.5","35.0.2"] | map({tag_name:("v"+.),draft:false,prerelease:false,published_at:"2026-10-15T08:10:00Z"})' > "$TEST_ROOT/releases-1.json"
  cat > "$TEST_ROOT/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -eu
url="${*: -1}"
case "$url" in
  *'releases?per_page=100&page='*)
    page="${url##*=}"
    cat "$TEST_ROOT/releases-$page.json"
    ;;
  *api.github.com*/releases/tags/*)
    printf '{"tag_name":"%s","prerelease":false,"draft":false}\n' "${url##*/}"
    ;;
  *hub.docker.com*)
    tag="${url##*/}"
    if [[ "${MOCK_MISSING_TAG:-}" == "$tag" ]]; then exit 22; fi
    digest="${MOCK_DIGEST:-sha256:0000000000000000000000000000000000000000000000000000000000000000}"
    if [[ "${MOCK_MISSING_ARM64:-false}" == true ]]; then
      printf '{"name":"%s","digest":"%s","images":[{"os":"linux","architecture":"amd64"}]}\n' "$tag" "$digest"
    else
      printf '{"name":"%s","digest":"%s","images":[{"os":"linux","architecture":"amd64"},{"os":"linux","architecture":"arm64"}]}\n' "$tag" "$digest"
    fi
    ;;
  *) exit 1 ;;
esac
MOCK
  chmod +x "$TEST_ROOT/bin/curl"
}

discover_live_fixture() {
  bash "$script" discover --wiki-file tests/fixtures/2026-supported.md \
    --today "${1:-2026-10-20}" --file "$inventory"
}

@test "upstream confirmation verifies release and both FPM architectures" {
  mock_upstream
  run discover_live_fixture
  [ "$status" -eq 0 ]
}

@test "missing upstream arm64 architecture rejects proposed manifest" {
  mock_upstream
  export MOCK_MISSING_ARM64=true
  run discover_live_fixture
  [ "$status" -ne 0 ]
  [[ "$output" == *'lacks amd64 or arm64'* ]]
  [ ! -f "$inventory" ]
}

@test "the manifest rejects an altered or incomplete Docker digest" {
  discover_fixture 2026-supported 2026-10-20
  jq '.versions[1].image = "nextcloud:34.0.5-fpm@sha256:invalid"' "$inventory" > "$TEST_ROOT/invalid.json"
  run bash "$script" matrix --file "$TEST_ROOT/invalid.json" --today 2026-10-20
  [ "$status" -ne 0 ]
}

@test "wiki discovery advances an already-approved major to the next patch" {
  discover_fixture 2026-supported 2026-10-20
  sed -e 's/\*\*35\.0\.2\*\*/**35.0.3**/' \
      -e 's/\*\*34\.0\.5\*\*/**34.0.6**/' \
      -e 's/\*\*33\.0\.10\*\*/**33.0.11**/' \
      tests/fixtures/2026-supported.md > "$TEST_ROOT/updated.md"
  run bash "$script" discover --wiki-file "$TEST_ROOT/updated.md" \
    --today 2026-11-12 --skip-upstream-check --file "$inventory"
  [ "$status" -eq 0 ]
  [[ "$output" == *'manifest updated'* ]]
  jq -e '[.versions[].image | split(":")[1] | split("-fpm@")[0]] == ["33.0.11","34.0.6","35.0.3"]' "$inventory"
}
@test "wiki discovery refreshes a rebuilt official image digest" {
  discover_fixture 2026-supported 2026-10-20
  mock_upstream
  export MOCK_DIGEST=sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
  run bash "$script" discover --wiki-file tests/fixtures/2026-supported.md \
    --today 2026-10-20 --file "$inventory"
  [ "$status" -eq 0 ]
  [[ "$output" == *'manifest updated'* ]]
  jq -e 'all(.versions[]; .image | endswith("@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"))' "$inventory"
  run bash "$script" discover --wiki-file tests/fixtures/2026-supported.md \
    --today 2026-10-20 --file "$inventory"
  [ "$status" -eq 0 ]
  [[ "$output" == *'manifest unchanged'* ]]
}
@test "stale wiki cannot downgrade an already-approved patch" {
  discover_fixture 2026-supported 2026-10-20
  jq '.versions[2].image = "nextcloud:35.0.10-fpm@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "$inventory" > "$TEST_ROOT/newer.json"
  cp "$TEST_ROOT/newer.json" "$inventory"
  run discover_fixture 2026-supported 2026-10-20
  [ "$status" -ne 0 ]
  [[ "$output" == *'downgrade'* ]]
  cmp "$TEST_ROOT/newer.json" "$inventory"
}

@test "web Dockerfile uses a complete SHA256 digest" {
  run grep -Eq '^FROM nginx:alpine@sha256:[a-f0-9]{64}$' .docker/web/Dockerfile
  [ "$status" -eq 0 ]
}

@test "published releases advance stale wiki and sort patch numbers numerically" {
  mock_upstream
  jq '. + [
    {tag_name:"v33.0.12",draft:false,prerelease:false,published_at:"2026-12-10T10:00:00Z"},
    {tag_name:"v34.0.7",draft:false,prerelease:false,published_at:"2026-12-10T10:00:00Z"},
    {tag_name:"v35.0.9",draft:false,prerelease:false,published_at:"2026-12-10T10:00:00Z"},
    {tag_name:"v35.0.10",draft:false,prerelease:false,published_at:"2026-12-10T10:00:00Z"},
    {tag_name:"v35.0.11rc1",draft:false,prerelease:false,published_at:"2026-12-10T10:00:00Z"},
    {tag_name:"v35.0.12",draft:false,prerelease:true,published_at:"2026-12-10T10:00:00Z"},
    {tag_name:"v35.0.13",draft:true,prerelease:false,published_at:null},
    {tag_name:"v35.0.14",draft:false,prerelease:false,published_at:"2027-01-01T10:00:00Z"},
    {tag_name:"v36.0.0",draft:false,prerelease:false,published_at:"2026-12-10T10:00:00Z"}
  ]' "$TEST_ROOT/releases-1.json" > "$TEST_ROOT/new.json"
  mv "$TEST_ROOT/new.json" "$TEST_ROOT/releases-1.json"
  run discover_live_fixture 2026-12-11
  [ "$status" -eq 0 ]
  jq -e '[.versions[].image | split(":")[1] | split("-fpm@")[0]] == ["33.0.12","34.0.7","35.0.10"]' "$inventory"
  run discover_live_fixture 2026-12-11
  [ "$status" -eq 0 ]
  [[ "$output" == *'manifest unchanged'* ]]
}

@test "published releases cannot downgrade an approved patch" {
  mock_upstream
  discover_fixture 2026-supported 2026-10-20
  jq '.versions[2].image = "nextcloud:35.0.10-fpm@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "$inventory" > "$TEST_ROOT/newer.json"
  cp "$TEST_ROOT/newer.json" "$inventory"
  run discover_live_fixture
  [ "$status" -ne 0 ]
  [[ "$output" == *'refusing incomplete discovery'* ]]
  cmp "$TEST_ROOT/newer.json" "$inventory"
}

@test "release list paginates when a maintained major is not covered" {
  mock_upstream
  jq 'map(select(.tag_name != "v33.0.10")) + [range(98) | {tag_name:("v36.0."+tostring),draft:false,prerelease:true,published_at:"2026-10-15T08:10:00Z"}]' "$TEST_ROOT/releases-1.json" > "$TEST_ROOT/page.json"
  jq 'map(select(.tag_name == "v33.0.10"))' "$TEST_ROOT/releases-1.json" > "$TEST_ROOT/releases-2.json"
  mv "$TEST_ROOT/page.json" "$TEST_ROOT/releases-1.json"
  run discover_live_fixture
  [ "$status" -eq 0 ]
  jq -e '[.versions[].major] == [33,34,35]' "$inventory"
}

@test "a release without an official image does not alter the reviewed manifest" {
  mock_upstream
  discover_fixture 2026-supported 2026-10-20
  cp "$inventory" "$TEST_ROOT/original.json"
  jq '. + [{tag_name:"v35.0.3",draft:false,prerelease:false,published_at:"2026-10-20T08:10:00Z"}]' "$TEST_ROOT/releases-1.json" > "$TEST_ROOT/new.json"
  mv "$TEST_ROOT/new.json" "$TEST_ROOT/releases-1.json"
  export MOCK_MISSING_TAG=35.0.3-fpm
  run discover_live_fixture
  [ "$status" -ne 0 ]
  [[ "$output" == *'retry on the next discovery'* ]]
  cmp "$TEST_ROOT/original.json" "$inventory"
  unset MOCK_MISSING_TAG
  run discover_live_fixture
  [ "$status" -eq 0 ]
  [[ "$(jq -r '.versions[-1].image' "$inventory")" == nextcloud:35.0.3-fpm@sha256:* ]]
}

@test "malformed release listing cannot replace reviewed manifest" {
  mock_upstream
  discover_fixture 2026-supported 2026-10-20
  cp "$inventory" "$TEST_ROOT/original.json"
  printf '{}\n' > "$TEST_ROOT/releases-1.json"
  run discover_live_fixture
  [ "$status" -ne 0 ]
  cmp "$TEST_ROOT/original.json" "$inventory"
}

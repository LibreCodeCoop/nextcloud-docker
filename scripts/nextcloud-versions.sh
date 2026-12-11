#!/usr/bin/env bash
# Reviewable Nextcloud stable-version inventory. Requires curl, awk and jq.
set -euo pipefail

source_url=https://github.com/nextcloud/server/wiki/Maintenance-and-Release-Schedule
wiki_url=https://raw.githubusercontent.com/wiki/nextcloud/server/Maintenance-and-Release-Schedule.md
repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
manifest="$repo_root/.github/nextcloud-supported.json"
command_name=${1:?Usage: nextcloud-versions.sh discover|matrix [options]}
shift
wiki_file=''
github_output=''
skip_upstream=false
today=$(date -u +%F)

error() {
  local message=$1
  printf '::error title=Nextcloud version discovery failed::%s\n' "$message" >&2
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    printf '**Nextcloud version discovery FAILED:** %s. Existing manifest was preserved.\n' "$message" >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 1
}
trap 'error "Unexpected failure at line $LINENO (exit $?)"' ERR

while (( $# )); do
  case "$1" in
    --file|--wiki-file|--github-output|--today)
      (( $# >= 2 )) || error "Missing argument for $1"
      case "$1" in
        --file) manifest=$2 ;;
        --wiki-file) wiki_file=$2 ;;
        --github-output) github_output=$2 ;;
        --today) today=$2 ;;
      esac
      shift 2
      ;;
    --skip-upstream-check) skip_upstream=true; shift ;;
    *) error "Unknown option: $1" ;;
  esac
done

[[ $today =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || error "Invalid date: $today"

# Validate the committed JSON before it can reach the build matrix or tag promotion.
validate_manifest() {
  local path=$1
  jq -e --arg source "$source_url" --arg month "${today:0:7}" '
    . as $root |
    ($root | type == "object") and
    (($root | keys) == ["schema_version","source","versions"]) and
    ($root.schema_version == 1) and ($root.source == $source) and
    ($root.versions | type == "array" and length >= 1 and length <= 5) and
    ($root.versions | all(.[];
      type == "object" and
      (keys == ["eol","image","major"]) and
      (.major | type == "number" and . >= 20 and . <= 99 and . == floor) and
      (.image | type == "string" and test("^nextcloud:[0-9]{2,3}[.][0-9]+[.][0-9]+-fpm@sha256:[a-f0-9]{64}$")) and
      ((.image | capture("^nextcloud:(?<major>[0-9]{2,3})[.]").major | tonumber) == .major) and
      (.eol | type == "string" and test("^20[0-9]{2}-(0[1-9]|1[0-2])$") and . >= $month)
    )) and
    ([$root.versions[].major] as $majors |
      ($majors == ($majors | unique | sort)) and
      all(range(1; ($majors | length)); . as $i | $majors[$i] == ($majors[$i-1] + 1)))
  ' "$path" > /dev/null || error "Invalid or EOL approved manifest: $path"
}

request() {
  curl --fail --silent --show-error --location --retry 2 --max-time 30 \
    -H 'User-Agent: librecode-nextcloud-version-discovery' "$@"
}

# The wiki owns support/EOL, not patch publication. Query published releases
# once for all maintained majors. Page until each wiki/approved floor is covered.
discover_published_releases() {
  local floors=$1 output=$2 page response count major floor candidate covered
  local headers=()
  if [[ -n ${GITHUB_TOKEN:-} ]]; then
    headers=(-H "Authorization: Bearer $GITHUB_TOKEN")
  fi
  : > "$output"
  for ((page=1; page<=5; page++)); do
    response=$(request "${headers[@]}" \
      "https://api.github.com/repos/nextcloud-releases/server/releases?per_page=100&page=$page") \
      || error "Cannot list upstream releases (page $page)"
    count=$(jq -er 'if type == "array" and all(.[]; type == "object" and
      (.tag_name | type == "string") and (.draft | type == "boolean") and
      (.prerelease | type == "boolean")) then length else error("invalid release list") end' \
      <<< "$response") || error "Invalid upstream release list"
    jq -r --arg today "$today" '
      .[] | select(.draft == false and .prerelease == false and
        (.tag_name | test("^v[0-9]+[.][0-9]+[.][0-9]+$"))) |
      if (.published_at | type == "string" and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T"))
      then select(.published_at[0:10] <= $today) | .tag_name | ltrimstr("v")
      else error("invalid stable release publication date") end
    ' <<< "$response" >> "$output" || error "Invalid upstream release metadata"

    covered=true
    while IFS=$'\t' read -r major floor; do
      candidate=$(latest_release "$major" "$output")
      if [[ -z $candidate || $(printf '%s\n' "$floor" "$candidate" | sort -V | tail -n 1) != "$candidate" ]]; then
        covered=false
        break
      fi
    done < "$floors"
    [[ $covered == false ]] || return 0
    (( count == 100 )) || break
  done
  error "Published releases do not cover all maintained version floors; refusing incomplete discovery"
}

latest_release() {
  local major=$1 releases=$2
  awk -F. -v major="$major" '$1 == major' "$releases" | sort -Vu | tail -n 1
}

verify_release() {
  local release=$1 github_tag docker_tag headers=()
  if [[ -n ${GITHUB_TOKEN:-} ]]; then
    headers=(-H "Authorization: Bearer $GITHUB_TOKEN")
  fi
  github_tag=$(request "${headers[@]}" \
    "https://api.github.com/repos/nextcloud-releases/server/releases/tags/v${release}") || error "Cannot verify official release v$release"
  jq -e --arg release "v$release" '
    .tag_name == $release and .prerelease == false and .draft == false
  ' <<< "$github_tag" > /dev/null || error "No official stable GitHub release v$release"

  docker_tag=$(request "https://hub.docker.com/v2/repositories/library/nextcloud/tags/${release}-fpm") || error "Official image nextcloud:${release}-fpm unavailable"
  jq -e --arg tag "${release}-fpm" '
    .name == $tag and
    (.images | any(.[]; .os == "linux" and .architecture == "amd64")) and
    (.images | any(.[]; .os == "linux" and .architecture == "arm64"))
  ' <<< "$docker_tag" > /dev/null || error "Official image nextcloud:${release}-fpm lacks amd64 or arm64"
  jq -er '.digest | select(test("^sha256:[a-f0-9]{64}$"))' <<< "$docker_tag"     || error "No valid digest for nextcloud:${release}-fpm"
}

case "$command_name" in
  matrix)
    validate_manifest "$manifest"
    matrix=$(jq -c '{include: [.versions[] | {major, tag: ((.major | tostring) + "-fpm"), image, release: (.image | split(":")[1] | split("-fpm@")[0])}]}' "$manifest")
    if [[ -n $github_output ]]; then
      printf 'matrix=%s\n' "$matrix" >> "$github_output"
    else
      printf '%s\n' "$matrix"
    fi
    printf 'Approved Nextcloud versions: %s\n' "$(jq -r '[.versions[].major | tostring] | join(", ")' "$manifest")" >&2
    ;;
  discover)
    tmpdir=$(mktemp -d)
    trap 'rm -rf "$tmpdir"' EXIT
    if [[ -n $wiki_file ]]; then
      cp -- "$wiki_file" "$tmpdir/wiki.md"
    else
      request "$wiki_url" > "$tmpdir/wiki.md"
    fi

    awk -f "$repo_root/scripts/parse-nextcloud-wiki.awk" "$tmpdir/wiki.md" > "$tmpdir/releases.tsv"
    # Validate the wiki and combine its patch floor with the reviewed inventory.
    # A stale wiki may never cause a downgrade, even during a release transition.
    while IFS=$'\t' read -r major release eol released; do
      [[ $eol =~ ^20[0-9]{2}-(0[1-9]|1[0-2])$ && $eol > "${today:0:7}" || $eol == "${today:0:7}" ]] \
        || error "Nextcloud $major is EOL or has invalid EOL month: $eol"
      [[ $released =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}$ && $released < $today || $released == "$today" ]] \
        || error "Nextcloud $major release date is invalid or in the future: $released"
      [[ $(date -u -d "$released" +%F 2>/dev/null) == "$released" ]] || error "Invalid release date: $released"
      floor=$release
      if [[ -f $manifest ]]; then
        approved_image=$(jq -r --argjson major "$major" '.versions[]? | select(.major == $major) | .image // empty' "$manifest")
        if [[ -n $approved_image ]]; then
          approved_release=${approved_image#nextcloud:}
          approved_release=${approved_release%%-fpm@*}
          floor=$(printf '%s\n' "$release" "$approved_release" | sort -V | tail -n 1)
          if [[ $skip_upstream == true && $floor != "$release" ]]; then
            error "Refusing to downgrade Nextcloud $major from $approved_release to $release"
          fi
        fi
      fi
      printf '%s\t%s\n' "$major" "$floor" >> "$tmpdir/floors.tsv"
    done < "$tmpdir/releases.tsv"

    if [[ $skip_upstream == false ]]; then
      discover_published_releases "$tmpdir/floors.tsv" "$tmpdir/published.txt"
    fi
    while IFS=$'\t' read -r major release eol _; do
      digest="sha256:$(printf "%064d" 0)"
      if [[ $skip_upstream == false ]]; then
        release=$(latest_release "$major" "$tmpdir/published.txt")
        digest=$(verify_release "$release") || error "Nextcloud $release is not yet verified in the official registry; retry on the next discovery"
      fi
      image="nextcloud:${release}-fpm@${digest}"
      printf '%s\t%s\t%s\n' "$major" "$image" "$eol" >> "$tmpdir/images.tsv"
    done < "$tmpdir/releases.tsv"

    jq -Rn --arg source "$source_url" '
      {schema_version: 1, source: $source,
       versions: ([inputs | split("\t") |
         {major: (.[0] | tonumber), image: .[1], eol: .[2]}] | sort_by(.major))}
    ' < "$tmpdir/images.tsv" > "$tmpdir/manifest.json"

    validate_manifest "$tmpdir/manifest.json"
    if [[ ! -f $manifest ]] || ! cmp -s "$tmpdir/manifest.json" "$manifest"; then
      cp -- "$tmpdir/manifest.json" "$manifest"
      status=updated
    else
      status=unchanged
    fi
    printf 'Nextcloud discovery: %s; manifest %s\n' \
      "$(jq -r '[.versions[].major | tostring] | join(", ")' "$manifest")" "$status"
    if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
      printf 'Nextcloud discovery: **%s**, manifest **%s**. Source: %s\n' \
        "$(jq -r '[.versions[].major | tostring] | join(", ")' "$manifest")" "$status" "$source_url" >> "$GITHUB_STEP_SUMMARY"
    fi
    ;;
  *) error "Expected discover or matrix, received $command_name" ;;
esac

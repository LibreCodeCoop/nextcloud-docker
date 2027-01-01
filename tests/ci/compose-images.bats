#!/usr/bin/env bats

setup() {
  REPO_ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
}

assert_published_images() {
  local file="$1" selected_tag="$2" expected_tag="$3" config

  # Compose config validates interpolation without pulling any registry image.
  # Empty selected_tag exercises the fallback even if a local .env exists.
  config=$(NEXTCLOUD_VERSION="$selected_tag" docker compose \
    --env-file /dev/null \
    --project-directory "$REPO_ROOT" \
    -f "$REPO_ROOT/$file" config --format json) || return 1

  jq -e --arg app_image "ghcr.io/librecodecoop/nextcloud-docker-app:$expected_tag" '
    .services.app.image == $app_image and
    .services.cron.image == $app_image and
    .services.web.image == "ghcr.io/librecodecoop/nextcloud-docker-web:main" and
    (.services.cron.entrypoint == ["/cron.sh"]) and
    ([.services.app, .services.cron, .services.web] | all(has("build") | not))
  ' <<< "$config" >/dev/null
}

@test "standard Compose defaults to the stable-fpm channel" {
  assert_published_images docker-compose.yml "" stable-fpm
}

@test "Garage S3 Compose defaults to the stable-fpm channel" {
  assert_published_images docker-compose-garages3.yml "" stable-fpm
}

@test "standard Compose applies an arbitrary image tag to both app and cron" {
  assert_published_images docker-compose.yml "test-version-fpm" "test-version-fpm"
}

@test "Garage S3 Compose applies an arbitrary image tag to both app and cron" {
  assert_published_images docker-compose-garages3.yml "test-version-fpm" "test-version-fpm"
}

assert_sessions_in_redis() {
  local config

  config=$(env -u REDIS_HOST -u REDIS_HOST_PASSWORD docker compose \
    --env-file /dev/null \
    --project-directory "$REPO_ROOT" \
    -f "$REPO_ROOT/$1" config --format json) || return 1

  # Without REDIS_HOST the image keeps sessions inside the container, and every
  # update logs the open tabs out.
  jq -e --arg data "$REPO_ROOT/volumes/redis" '
    .services.app.environment.REDIS_HOST == "redis" and
    (.services.app.environment.REDIS_HOST_PASSWORD == null) and
    (.services.redis.volumes | any(.source == $data and .target == "/data"))
  ' <<< "$config" >/dev/null
}

@test "standard Compose keeps sessions in Redis, on a permanent folder" {
  assert_sessions_in_redis docker-compose.yml
}

@test "Garage S3 Compose keeps sessions in Redis, on a permanent folder" {
  assert_sessions_in_redis docker-compose-garages3.yml
}

@test "sample environment selects the moving stable-fpm channel" {
  run grep -Fx "NEXTCLOUD_VERSION=stable-fpm" "$REPO_ROOT/.env.example"
  [ "$status" -eq 0 ]
}

@test "maintainer builds use the reviewed upstream base independent of the Compose channel" {
  local approved_base target
  # A dry run must not invoke Docker, even through recursive make recipes.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export DOCKER_CALL_LOG="$BATS_TEST_TMPDIR/docker.log"
  cat > "$BATS_TEST_TMPDIR/bin/docker" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DOCKER_CALL_LOG"
exit 99
MOCK
  chmod +x "$BATS_TEST_TMPDIR/bin/docker"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  approved_base=$(jq -er '.versions[-1].image' "$REPO_ROOT/.github/nextcloud-supported.json")

  for target in test-current-app-image scan-images; do
    run make --no-print-directory -n -C "$REPO_ROOT" "$target"
    [ ! -e "$DOCKER_CALL_LOG" ]
    [ "$status" -eq 0 ]
    [[ "$output" == *"base_image='$approved_base'"* ]]
    [[ "$output" == *'NEXTCLOUD_BASE_IMAGE=$base_image'* ]]
  done
}

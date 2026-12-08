# shellcheck shell=bash
# Spec of builder/build_image.sh, run the way the web app runs it in a
# sandbox: in a plain Debian container (standing in for Render's default
# sandbox image) with root, BuildKit binaries, and a local registry to push to.
#
#   shellspec test/e2e/build_image_spec.sh
#
# Env: BUILDKIT_IMAGE (default moby/buildkit:v0.35.0), DEBIAN_IMAGE (default
# debian:trixie-slim), REGISTRY_IMAGE (default registry:2), BASE_IMAGE and
# PG_MAJOR (build args), CA_BUNDLE (CA file to give the container; default
# the host's).

NETWORK=pgm-build-test
REGISTRY=pgm-build-registry
RUNNER=pgm-build-runner
CONTAINER=pgm-build-image
# The image, as the build pushes it and as this host pulls it.
PUSHED_AS="$REGISTRY:5000/pg-migrate:test"
IMAGE=127.0.0.1:5055/pg-migrate:test
BUILDKIT_IMAGE="${BUILDKIT_IMAGE:-moby/buildkit:v0.35.0}"
DEBIAN_IMAGE="${DEBIAN_IMAGE:-debian:trixie-slim}"
REGISTRY_IMAGE="${REGISTRY_IMAGE:-registry:2}"

# pull_quietly IMAGE...: pulls each image unless it's here already, without
# docker's progress on stderr (a hook that writes to stderr fails).
pull_quietly() {
  local image
  for image in "$@"; do
    docker image inspect "$image" >/dev/null 2>&1 || docker pull -q "$image" >/dev/null || return 1
  done
}

set_up_a_sandbox() {
  local cid b
  remove_the_sandbox
  WORK="$(mktemp -d)"
  pull_quietly "$REGISTRY_IMAGE" "$BUILDKIT_IMAGE" "$DEBIAN_IMAGE"
  docker network create "$NETWORK" >/dev/null
  docker run -d --name "$REGISTRY" --network "$NETWORK" -p 127.0.0.1:5055:5000 "$REGISTRY_IMAGE" >/dev/null
  # BuildKit binaries from the official image (the sandbox downloads the release).
  cid="$(docker create "$BUILDKIT_IMAGE")"
  mkdir -p "$WORK/bin"
  for b in buildkitd buildctl buildkit-runc; do docker cp -q "$cid:/usr/bin/$b" "$WORK/bin/$b"; done
  docker rm "$cid" >/dev/null
  # The build context exactly as the web app uploads it.
  mkdir -p "$WORK/ctx"
  cp -R image sandbox builder .dockerignore "$WORK/ctx/"
}

remove_the_sandbox() {
  docker rm -f "$REGISTRY" "$RUNNER" "$CONTAINER" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
  docker rmi -f "$IMAGE" >/dev/null 2>&1 || true
  if [ -n "${WORK:-}" ]; then rm -rf "$WORK"; fi
}

# The plain Debian image has no CA certificates; Render's default image does.
build_in_the_sandbox() {
  docker run --name "$RUNNER" --network "$NETWORK" --privileged \
    -v "$WORK/ctx:/tmp/pgm-build:ro" -v "$WORK/bin:/opt/bk:ro" \
    -v "${CA_BUNDLE:-/etc/ssl/certs/ca-certificates.crt}:/etc/ssl/certs/ca-certificates.crt:ro" \
    -e IMAGE_REF="$PUSHED_AS" -e REGISTRY_INSECURE=1 \
    -e BUILDKIT_BIN_DIR=/opt/bk -e GIT_SHA=test -e PG_MAJOR="${PG_MAJOR:-17}" \
    -e BASE_IMAGE="${BASE_IMAGE:-}" \
    "$DEBIAN_IMAGE" bash /tmp/pgm-build/builder/build_image.sh
}

# A container of the pushed image, as a sandbox runs it (its CMD sleeps).
start_a_container() { docker run -d --pull never --name "$CONTAINER" "$IMAGE" >/dev/null; }
remove_the_container() { docker rm -f "$CONTAINER" >/dev/null 2>&1 || true; }

# in_the_container SHELL-CODE: runs SHELL-CODE in that container.
in_the_container() { docker exec "$CONTAINER" bash -c "$1"; }

Describe 'builder/build_image.sh, in a plain Debian container with BuildKit and a registry'
  BeforeAll set_up_a_sandbox
  AfterAll remove_the_sandbox

  Describe 'run as the web app runs it'
    BeforeAll 'capture build build_in_the_sandbox'

    It 'builds the image and pushes it'
      Assert succeeded build
    End

    It "prints the digest of the image it pushed"
      The variable build should match regex '^DIGEST=sha256:[0-9a-f]{64}$'
    End
  End

  Describe 'The image it pushed'
    It 'is in the registry'
      Assert succeeds docker pull -q "$IMAGE"
    End

    Describe 'run as a sandbox runs it'
      BeforeAll start_a_container
      AfterAll remove_the_container

      It 'records the commit it was built from'
        When call in_the_container 'cat /opt/migrate/image.env'
        The output should have line 'IMAGE_REVISION=test'
      End

      It 'has Bucardo'
        When call in_the_container 'bucardo --version'
        The output should match regex '^bucardo version '
      End

      It 'has the migration scripts'
        Assert in_the_container 'test -x /opt/migrate/preflight.sh'
      End

      It 'starts its control cluster with Bucardo already installed'
        When call in_the_container '/opt/migrate/start_local.sh 2>&1'
        The status should be success
        The output should include 'Bucardo already installed'
      End

      It 'has saved no password, even once its control cluster runs'
        When call in_the_container 'if test -e /var/lib/postgresql/.pgpass; then echo "a .pgpass"; else echo none; fi'
        The output should eq none
      End
    End
  End
End

#!/usr/bin/env bash
# Installs the test frameworks, pinned and checked against their sha256, into
# test/.tools/bin:
#
#   bashunit   unit tests of the shell helpers (test/unit)    https://bashunit.com
#   shellspec  end-to-end specs (test/e2e)                    https://shellspec.info
#
#   test/install_tools.sh
#   export PATH="$PWD/test/.tools/bin:$PATH"
#   bashunit                                  # every unit test
#   shellspec test/e2e/migration_spec.sh      # see README.md, Testing
#
# Installing again with the same versions does nothing.
set -euo pipefail

BASHUNIT_VERSION=0.53.0
# The release's own checksum asset.
BASHUNIT_SHA256=21661108a5d7a396c16ffb74af14c43affcc18d7f68cd0fb3d8768559cc2d690
SHELLSPEC_VERSION=0.28.1
# ShellSpec publishes no checksum. This is the hash of the release's
# shellspec-dist.tar.gz, whose files are identical to the 0.28.1 git tag's.
SHELLSPEC_SHA256=350d3de04ba61505c54eda31a3c2ee912700f1758b1a80a284bc08fd8b6c5992

TOOLS="$(cd "$(dirname "$0")" && pwd)/.tools"
mkdir -p "$TOOLS/bin"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
fetch() { # fetch URL SHA256 FILE
  curl -fsSL --retry 3 -o "$3" "$1"
  local got
  got="$(sha256 "$3")"
  [ "$got" = "$2" ] || { echo "$1: sha256 is $got, expected $2" >&2; exit 1; }
}

if [ "$(cat "$TOOLS/bashunit.version" 2>/dev/null)" != "$BASHUNIT_VERSION" ]; then
  fetch "https://github.com/TypedDevs/bashunit/releases/download/$BASHUNIT_VERSION/bashunit" "$BASHUNIT_SHA256" "$tmp/bashunit"
  install -m 0755 "$tmp/bashunit" "$TOOLS/bin/bashunit"
  echo "$BASHUNIT_VERSION" >"$TOOLS/bashunit.version"
fi

if [ "$(cat "$TOOLS/shellspec.version" 2>/dev/null)" != "$SHELLSPEC_VERSION" ]; then
  fetch "https://github.com/shellspec/shellspec/releases/download/$SHELLSPEC_VERSION/shellspec-dist.tar.gz" "$SHELLSPEC_SHA256" "$tmp/shellspec.tar.gz"
  rm -rf "$TOOLS/shellspec"
  tar -xzf "$tmp/shellspec.tar.gz" -C "$TOOLS"
  ln -sfn ../shellspec/shellspec "$TOOLS/bin/shellspec"
  echo "$SHELLSPEC_VERSION" >"$TOOLS/shellspec.version"
fi

echo "bashunit $BASHUNIT_VERSION and shellspec $SHELLSPEC_VERSION in $TOOLS/bin"

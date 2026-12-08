#!/usr/bin/env bash
# Which pg_dump a migration uses: pick_client_major SOURCE TARGET MAJOR...
# picks from the client majors the image has (sandbox/lib.sh).

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

IMAGE_MAJORS=(14 15 16 17 18)

function set_up_before_script() {
  load_sandbox_env
}

function test_picks_the_target_s_major() {
  assert_same 17 "$(pick_client_major 14 17 "${IMAGE_MAJORS[@]}")"
}

function test_picks_the_one_major_of_a_source_and_target_on_the_same_one() {
  assert_same 14 "$(pick_client_major 14 14 "${IMAGE_MAJORS[@]}")"
}

function test_picks_the_newest_for_a_target_newer_than_all() {
  assert_same 18 "$(pick_client_major 16 19 "${IMAGE_MAJORS[@]}")"
}

function test_picks_the_source_s_major_for_a_target_older_than_the_source() {
  assert_same 17 "$(pick_client_major 17 15 "${IMAGE_MAJORS[@]}")"
}

function test_picks_the_target_s_major_for_a_source_older_than_all() {
  assert_same 15 "$(pick_client_major 12 15 "${IMAGE_MAJORS[@]}")"
}

function test_picks_the_oldest_for_a_target_older_than_all() {
  assert_same 14 "$(pick_client_major 13 13 "${IMAGE_MAJORS[@]}")"
}

function test_ignores_the_order_of_the_majors() {
  assert_same 16 "$(pick_client_major 15 16 18 16 14 17 15)"
}

function test_picks_none_when_no_major_can_read_the_source() {
  assert_false pick_client_major 19 19 "${IMAGE_MAJORS[@]}"
}

function test_client_pg_dump_finds_none_outside_the_image() {
  assert_false client_pg_dump 99
}

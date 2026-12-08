#!/usr/bin/env bash
# acquire_lock (sandbox/lib.sh): one migration step at a time. copy_data.sh
# runs start_sync.sh under its own lock (MIGRATE_LOCK_HELD=1), and only that
# one child gets it.

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

function set_up_before_script() {
  load_sandbox_env
  ensure_dirs
}

function set_up() {
  bashunit::skip_unless_command flock
}

# A step is a script: a process of its own.
in_a_step_holding_the_lock() { ( acquire_lock && "$@" ); }
another_step_takes_the_lock() { ( acquire_lock ) 2>/dev/null && echo got || echo held; }

# The child a step runs with MIGRATE_LOCK_HELD=1, and that child's own child.
child_run_with_migrate_lock_held() {
  MIGRATE_LOCK_HELD=1 bash -c '
    . "$1/sandbox/env.sh"
    acquire_lock && echo "the child got it, and MIGRATE_LOCK_HELD is ${MIGRATE_LOCK_HELD:-unset}"
    ( acquire_lock ) 2>/dev/null && echo "its own child got it" || echo "its own child: held"' _ "$REPO_ROOT" 2>/dev/null
}

function test_another_step_cannot_take_the_lock_while_a_step_holds_it() {
  assert_same held "$(in_a_step_holding_the_lock another_step_takes_the_lock)"
}

function test_a_step_hands_the_lock_to_the_child_it_runs_with_migrate_lock_held_but_no_further() {
  assert_same "$(printf '%s\n' 'the child got it, and MIGRATE_LOCK_HELD is unset' 'its own child: held')" \
    "$(in_a_step_holding_the_lock child_run_with_migrate_lock_held)"
}

function test_the_lock_is_free_once_the_step_ends() {
  in_a_step_holding_the_lock true

  assert_same got "$(another_step_takes_the_lock)"
}

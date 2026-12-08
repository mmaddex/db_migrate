#!/usr/bin/env bash
# copy_plan (sandbox/lib.sh): which tables Copy data splits into chunks, and
# the block range each chunk copies. A plan line is:
#   table<TAB>part<TAB>parts<TAB>first block<TAB>end block<TAB>bytes<TAB>table bytes

# shellcheck source=test/unit/helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

GB=$((1024 * 1024 * 1024))

function set_up_before_script() {
  load_sandbox_env
  LARGE_TABLES="$(table_sizes public.events $((300 * GB)) public.users $((20 * GB)) public.tiny 8192)"
  PLAN="$(copy_plan 4 auto 1 <<<"$LARGE_TABLES")"
}

# table_sizes NAME BYTES...: the tables as copy_sizes gives them, with BYTES
# of heap in blocks of 8 kB: name<TAB>blocks<TAB>bytes.
table_sizes() {
  while [ $# -gt 0 ]; do
    printf '%s\t%s\t%s\n' "$1" $(($2 / 8192)) "$2"
    shift 2
  done
}
# one_table BLOCKS BYTES: public.t, with that many blocks and bytes.
one_table() { printf 'public.t\t%s\t%s\n' "$1" "$2"; }

items_of() { awk -F'\t' -v t="$1" '$1 == t'; }   # items_of TABLE <PLAN
count() { grep -c .; }                             # count <LINES

# Every block is in exactly one range, however the sizes divide: the first
# range starts at 0, each starts where the one before ended, the last has no
# end. Prints ok, or what's wrong.
ranges_cover_every_block_once() {
  sort -t "$(printf '\t')" -k2,2n | awk -F'\t' '
    NR == 1 && $4 != 0 { bad = 1 } NR > 1 && $4 != prev { bad = 1 } { prev = $5; n = NR; parts = $3 }
    END { print ((bad || prev != "-" || n != parts) ? "gap or overlap" : "ok") }'
}

# ---------------------------------------------------------- chunk size

function test_auto_chunks_aim_at_8_items_per_job() {
  assert_same $((10 * GB)) "$(copy_chunk_bytes $((320 * GB)) 4 auto)"
}

function test_auto_chunks_are_at_least_1_gb() {
  assert_same "$GB" "$(copy_chunk_bytes $((2 * GB)) 4 auto)"
}

function test_auto_chunks_are_at_most_32_gb() {
  assert_same $((32 * GB)) "$(copy_chunk_bytes $((5 * 1024 * GB)) 4 auto)"
}

function test_a_number_is_the_chunk_size_in_mb() {
  assert_same $((5 * 1024 * 1024)) "$(copy_chunk_bytes $((320 * GB)) 4 5)"
}

function test_copy_chunk_mb_accepts_auto_0_and_a_whole_number() {
  local value
  for value in auto 0 64; do
    assert_true copy_chunk_mb_ok "$value"
  done
}

function test_copy_chunk_mb_refuses_anything_else() {
  local value
  for value in '' 1.5 -1 big; do
    assert_false copy_chunk_mb_ok "$value"
  done
}

# ---------------------------------------------------------------- plan

function test_the_dominant_table_is_split_into_chunks_of_10_gb() {
  assert_same 30 "$(items_of public.events <<<"$PLAN" | count)"
}

function test_a_table_larger_than_a_chunk_is_split_too() {
  assert_same 2 "$(items_of public.users <<<"$PLAN" | count)"
}

function test_a_small_table_is_one_item_without_a_block_range() {
  assert_same "$(printf 'public.tiny\t1\t1\t-\t-\t8192\t8192')" "$(items_of public.tiny <<<"$PLAN")"
}

function test_ranges_start_at_block_0_and_follow_each_other() {
  assert_same "0 1310720 1310720 2621440" \
    "$(awk -F'\t' '$1 == "public.events" && $2 <= 2 { printf "%s%s %s", sep, $4, $5; sep = " " }' <<<"$PLAN")"
}

function test_the_last_range_has_no_end() {
  assert_same "$(printf '30\t38010880\t-')" \
    "$(awk -F'\t' -v OFS='\t' '$1 == "public.events" && $2 == 30 { print $3, $4, $5 }' <<<"$PLAN")"
}

function test_items_come_largest_first() {
  assert_same $((10 * GB)) "$(head -n1 <<<"$PLAN" | cut -f6)"
  assert_same public.tiny "$(tail -n1 <<<"$PLAN" | cut -f1)"
}

function test_copy_chunk_mb_0_splits_nothing() {
  assert_same 3 "$(copy_plan 4 0 1 <<<"$LARGE_TABLES" | count)"
}

function test_nothing_is_split_on_heroku_older_than_postgres_14() {
  assert_same 3 "$(copy_plan 4 auto 0 <<<"$LARGE_TABLES" | count)"
}

function test_copy_chunk_mb_102400_makes_chunks_of_100_gb() {
  assert_same 3 "$(copy_plan 4 102400 1 <<<"$LARGE_TABLES" | items_of public.events | count)"
}

function test_a_table_of_one_block_is_not_split() {
  assert_same 1 "$(one_table 1 $((5 * GB)) | copy_plan 4 1 1 | count)"
}

function test_there_are_no_more_chunks_than_blocks() {
  assert_same 3 "$(one_table 3 $((5 * GB)) | copy_plan 4 1024 1 | count)"
}

function test_ranges_cover_every_block_exactly_once() {
  local blocks gb
  while read -r blocks gb; do
    assert_same ok "$(one_table "$blocks" $((gb * GB)) | copy_plan 4 1024 1 | ranges_cover_every_block_once)" \
      "ranges cover $blocks blocks once ($gb GB, chunks of 1 GB)"
  done <<'EOF'
1000 25
997 7
10 9
3 2
EOF
}

function test_ten_blocks_of_9_gb_are_as_many_chunks_as_ranges_of_two_blocks() {
  assert_same 5 "$(one_table 10 $((9 * GB)) | copy_plan 4 1024 1 | count)"
}

# ------------------------------------------------------------- summary

function test_the_summary_names_the_largest_table_and_its_share() {
  assert_contains 'the largest, public.events, is 300 GB (94%)' "$(copy_plan_summary 4 auto 1 <<<"$PLAN")"
}

function test_the_summary_says_what_is_split() {
  assert_contains '2 table(s) larger than a chunk (10 GB, COPY_CHUNK_MB=auto) are split into 32 chunks; 4 job(s) copy 33 item(s)' \
    "$(copy_plan_summary 4 auto 1 <<<"$PLAN")"
}

function test_the_summary_with_copy_chunk_mb_0() {
  assert_contains 'No table is split: COPY_CHUNK_MB is 0' \
    "$(copy_plan 4 0 1 <<<"$LARGE_TABLES" | copy_plan_summary 4 0 1)"
}

function test_the_summary_on_heroku_older_than_postgres_14() {
  assert_contains 'older than Postgres 14' "$(copy_plan 4 auto 0 <<<"$LARGE_TABLES" | copy_plan_summary 4 auto 0)"
}

function test_the_summary_when_no_table_is_larger_than_a_chunk() {
  assert_contains 'No table is larger than a chunk (1024 MB, COPY_CHUNK_MB=auto), so none is split' \
    "$(table_sizes public.a $((100 * 1024 * 1024)) | copy_plan 4 auto 1 | copy_plan_summary 4 auto 1)"
}

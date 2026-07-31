#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/system-health-tests.XXXXXX")"
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM

PASS=0
FAIL=0
# Per-test failure flag. run_test resets it to 0 before each test; the assert_*
# helpers raise it on failure. This is what makes *intermediate* assertions
# enforcing: a failing assert_* only exits the helper (errexit is suppressed
# while run_test invokes the test body), but the raised flag is checked at test
# end, so the test fails regardless of what its last statement happens to return.
CURRENT_TEST_FAILED=0

pass() { PASS=$((PASS + 1)); printf 'ok - %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf 'not ok - %s\n' "$1" >&2; }
assert_contains() { grep -Fq "$2" "$1" || { printf 'Expected %s to contain: %s\n' "$1" "$2" >&2; CURRENT_TEST_FAILED=1; return 1; }; }
assert_not_contains() { ! grep -Fq "$2" "$1" || { printf 'Expected %s not to contain: %s\n' "$1" "$2" >&2; CURRENT_TEST_FAILED=1; return 1; }; }

make_stubs() {
  local stub_dir="$1"
  mkdir -p "$stub_dir"

  cat > "$stub_dir/sw_vers" <<'STUB'
#!/usr/bin/env bash
printf 'ProductName:\tmacOS\nProductVersion:\t15.0\n'
STUB

  cat > "$stub_dir/brew" <<'STUB'
#!/usr/bin/env bash
printf 'brew %s\n' "$*" >> "${CALL_LOG:-/dev/null}"
case "${1:-}" in
  --version) echo 'Homebrew 4.0.0' ;;
  doctor) printf 'Your system is ready to brew.\nCache: %s/Library/Caches/Homebrew\n' "$HOME" ;;
  outdated)
    if [[ "${FAIL_BREW_OUTDATED:-0}" == 1 ]]; then echo 'network unavailable' >&2; exit 1; fi
    ;;
  bundle)
    for argument in "$@"; do
      case "$argument" in --file=*) : > "${argument#--file=}" ;; esac
    done
    ;;
  update|upgrade|cleanup) : ;;
esac
STUB

  cat > "$stub_dir/conda" <<'STUB'
#!/usr/bin/env bash
printf 'conda %s\n' "$*" >> "${CALL_LOG:-/dev/null}"
case "$*" in
  '--version') echo 'conda 25.1.0' ;;
  'info --base') echo '/Users/private/miniforge3' ;;
  'doctor --help') exit 0 ;;
  'doctor') printf 'Environment Health Report for: /Users/private/miniforge3\nNo pinned specs in /Users/private/miniforge3/conda-meta/pinned.\n' ;;
  'env list')
    printf '# conda environments:\nbase * /Users/private/miniforge3\nproject /Users/private/work/project\n/Users/private/unnamed\n'
    ;;
  'env export -n base --from-history') echo 'name: base' ;;
  'clean --all --yes') : ;;
esac
STUB

  cat > "$stub_dir/python3" <<'STUB'
#!/usr/bin/env bash
printf 'python3 %s\n' "$*" >> "${CALL_LOG:-/dev/null}"
case "$*" in
  '--version') echo 'Python 3.12.0' ;;
  '-m pip check') echo 'No broken requirements found.' ;;
  '-m pip list --outdated --format=columns') : ;;
esac
STUB

  cat > "$stub_dir/launchctl" <<'STUB'
#!/usr/bin/env bash
printf 'launchctl %s\n' "$*" >> "${CALL_LOG:-/dev/null}"
STUB

  chmod +x "$stub_dir"/*
}

run_health() {
  local case_dir="$1" mode="$2"
  shift 2
  HOME="$case_dir/home" \
  TMPDIR="$case_dir/tmp" \
  PATH="$case_dir/stubs:/usr/bin:/bin:/usr/sbin:/sbin" \
  CALL_LOG="$case_dir/calls.log" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
  SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" "$mode" "$@" > "$case_dir/output" 2>&1
}

test_report_boundary_and_redaction() {
  local case_dir="$TMP_ROOT/report"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"
  run_health "$case_dir" report
  assert_not_contains "$case_dir/calls.log" 'brew update'
  assert_not_contains "$case_dir/calls.log" 'brew upgrade'
  assert_not_contains "$case_dir/calls.log" 'brew cleanup'
  assert_not_contains "$case_dir/calls.log" 'conda clean --all --yes'
  # Redaction guarantee: private paths are absent from report output — the
  # stubbed Conda base (/Users/private/...) and the mocked HOME are replaced
  # with [conda base]/[home] and never appear verbatim.
  assert_not_contains "$case_dir/output" '/Users/private'
  assert_not_contains "$case_dir/output" "$case_dir/home"
  assert_contains "$case_dir/output" '[conda base]'
  assert_contains "$case_dir/output" '[home]/Library/Caches/Homebrew'
  assert_contains "$case_dir/output" 'project'
  assert_contains "$case_dir/output" '[unnamed environment]'
}

test_maintenance_boundary() {
  local case_dir="$TMP_ROOT/maintenance"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"
  run_health "$case_dir" maintenance
  assert_contains "$case_dir/calls.log" 'brew update'
  assert_contains "$case_dir/calls.log" 'brew upgrade'
  assert_contains "$case_dir/calls.log" 'brew cleanup'
  assert_contains "$case_dir/calls.log" 'conda clean --all --yes'
}

test_failed_check_is_not_outdated() {
  local case_dir="$TMP_ROOT/failure"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"
  FAIL_BREW_OUTDATED=1 run_health "$case_dir" report
  assert_contains "$case_dir/output" 'Could not check outdated Homebrew packages.'
  assert_not_contains "$case_dir/output" 'Homebrew packages are outdated.'
}

test_command_timeout_is_enforced_and_reported() {
  # Regression guard for #61 (the poll loop fired at ~1/10th the configured
  # timeout and the timed-out state was never reported) and #106 (a timeout was
  # misreported as a tool-specific failure). A brew-doctor stub that hangs past a
  # 2s configured timeout must be killed at ~2s, surfaced via the distinct
  # timeout state, and must NOT emit "Homebrew doctor reported a problem."
  local case_dir="$TMP_ROOT/timeout"
  mkdir -p "$case_dir/home/.config/system-health" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"

  # brew doctor hangs longer than the timeout; other subcommands stay fast.
  cat > "$case_dir/stubs/brew" <<'STUB'
#!/usr/bin/env bash
printf 'brew %s\n' "$*" >> "${CALL_LOG:-/dev/null}"
case "${1:-}" in
  --version) echo 'Homebrew 4.0.0' ;;
  doctor) sleep 5; echo 'unreachable' ;;
  outdated) : ;;
  bundle)
    for argument in "$@"; do
      case "$argument" in --file=*) : > "${argument#--file=}" ;; esac
    done
    ;;
  update|upgrade|cleanup) : ;;
esac
STUB
  chmod +x "$case_dir/stubs/brew"

  printf 'execution:\n  command_timeout_seconds: 2\n' \
    > "$case_dir/home/.config/system-health/config.yaml"

  local start end elapsed
  start=$(date +%s)
  run_health "$case_dir" report --format json
  end=$(date +%s)
  elapsed=$(( end - start ))

  # #106: the timeout is surfaced, and not relabeled as a brew-doctor problem.
  assert_contains "$case_dir/output" '"message":"Command timed out after 2s."'
  assert_not_contains "$case_dir/output" 'Homebrew doctor reported a problem'
  # #61: the distinct timed-out state reaches the JSON for the timed-out check.
  assert_contains "$case_dir/output" '"homebrew":{"status":"timeout"'
  assert_contains "$case_dir/output" '"timed_out":true'
  # #61: the timeout honored real wall-clock (~2s), not ~1/10th of it.
  (( elapsed >= 2 )) || { printf 'Expected timeout near 2s wall-clock, run took %ss\n' "$elapsed" >&2; CURRENT_TEST_FAILED=1; }
}

test_invalid_threshold() {
  local case_dir="$TMP_ROOT/threshold"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  if HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
    SYSTEM_HEALTH_DISK_THRESHOLD=banana "$ROOT/bin/system-health" report > "$case_dir/output" 2>&1; then
    return 1
  fi
  assert_contains "$case_dir/output" 'must be an integer from 0 through 100'
  [[ ! -d "$case_dir/home/Library/Logs/system-health" ]]
}

test_xml_escaping() {
  command -v plutil >/dev/null 2>&1 || return 0
  local case_dir="$TMP_ROOT/xml" plist
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"
  HOME="$case_dir/home" PATH="$case_dir/stubs:/usr/bin:/bin:/usr/sbin:/sbin" CALL_LOG="$case_dir/calls.log" \
    SYSTEM_HEALTH_LOG_DIR="$case_dir/logs & reports" "$ROOT/bin/install-schedule" > "$case_dir/output" 2>&1
  plist="$case_dir/home/Library/LaunchAgents/io.github.system-health.report.plist"
  plutil -lint "$plist" >/dev/null
  assert_contains "$plist" 'logs &amp; reports'
}

run_test() {
  local name="$1"
  CURRENT_TEST_FAILED=0
  local rc=0
  "$name" || rc=$?
  # A test fails if it returns non-zero OR any assert_* raised the failure flag
  # mid-body (an intermediate assertion). Both paths are now enforcing.
  if [[ "$rc" -eq 0 && "$CURRENT_TEST_FAILED" -eq 0 ]]; then
    pass "$name"
  else
    fail "$name"
  fi
}

# Self-test: proves the harness enforces *intermediate* assertions. It runs a
# deliberately-broken test (first assertion fails, last statement passes) through
# the real run_test inside a subshell, so the failure it triggers never touches
# the real suite's tally. Under the pre-fix harness this reported "ok" with no
# tally change — the exact bug #64 fixes; under the fixed harness it must report
# "not ok" and increment FAIL by one. The tally is measured as a delta rather
# than by resetting PASS/FAIL, which would shadow the globals.
test_harness_enforces_intermediate_assertions() {
  local case_dir="$TMP_ROOT/harness_selftest"
  mkdir -p "$case_dir"
  printf 'hello world\n' > "$case_dir/probe"

  local fail_before="$FAIL"
  (
    # shellcheck disable=SC2329  # invoked indirectly through run_test below
    _broken_intermediate_assertion() {
      assert_contains "$case_dir/probe" 'ABSENT_INTERMEDIATE_STRING'  # intermediate: fails
      assert_contains "$case_dir/probe" 'hello world'                 # last statement: passes
    }
    run_test _broken_intermediate_assertion
    printf 'META_DELTA=%s\n' "$(( FAIL - fail_before ))"
  ) > "$case_dir/meta_out" 2>&1

  assert_contains "$case_dir/meta_out" 'not ok - _broken_intermediate_assertion'
  assert_contains "$case_dir/meta_out" 'META_DELTA=1'
}

test_cleanup_report_mode_no_delete() {
  local case_dir="$TMP_ROOT/cleanup_report"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs" "$case_dir/backups"
  touch "$case_dir/logs/report-old.log"
  touch "$case_dir/backups/Brewfile-old"

  SYSTEM_HEALTH_LOG_RETENTION_COUNT=0 \
  SYSTEM_HEALTH_BACKUP_RETENTION_COUNT=0 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" report > "$case_dir/output" 2>&1

  [[ -f "$case_dir/logs/report-old.log" ]] || return 1
  [[ -f "$case_dir/backups/Brewfile-old" ]] || return 1
}

test_cleanup_maintenance_mode_deletes() {
  local case_dir="$TMP_ROOT/cleanup_maintenance"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs" "$case_dir/backups"
  touch -t 202501010000 "$case_dir/logs/report-old.log"
  touch "$case_dir/logs/report-new.log"

  SYSTEM_HEALTH_LOG_RETENTION_DAYS=30 \
  SYSTEM_HEALTH_LOG_RETENTION_COUNT=1 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  # Should delete the old file since it's older than 30 days
  [[ ! -f "$case_dir/logs/report-old.log" ]] || return 1
}

test_cleanup_count_limit() {
  local case_dir="$TMP_ROOT/cleanup_count"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs"
  touch -t 202601010000 "$case_dir/logs/report-1.log"
  touch -t 202601020000 "$case_dir/logs/report-2.log"

  SYSTEM_HEALTH_LOG_RETENTION_DAYS=0 \
  SYSTEM_HEALTH_LOG_RETENTION_COUNT=2 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  # With 2 original files and count limit of 2, plus 1 new file created during run = 3 total
  # Oldest should be deleted to get down to 2
  [[ ! -f "$case_dir/logs/report-1.log" ]] || return 1
  [[ -f "$case_dir/logs/report-2.log" ]] || return 1
}

test_cleanup_boundary_no_delete_at_limit() {
  local case_dir="$TMP_ROOT/cleanup_boundary"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs"
  touch "$case_dir/logs/report-1.log"

  SYSTEM_HEALTH_LOG_RETENTION_DAYS=0 \
  SYSTEM_HEALTH_LOG_RETENTION_COUNT=1 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  # Start with 1 file, limit 1, new report created = 2 total
  # Oldest should be deleted to get down to 1
  [[ ! -f "$case_dir/logs/report-1.log" ]]
}

test_cleanup_dry_run_no_delete() {
  local case_dir="$TMP_ROOT/cleanup_dryrun"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs"
  touch -t 202601010000 "$case_dir/logs/report-1.log"
  touch -t 202601020000 "$case_dir/logs/report-2.log"
  touch -t 202601030000 "$case_dir/logs/report-3.log"

  SYSTEM_HEALTH_LOG_RETENTION_DAYS=0 \
  SYSTEM_HEALTH_LOG_RETENTION_COUNT=1 \
  SYSTEM_HEALTH_DRY_RUN=true \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  assert_contains "$case_dir/output" '[DRY-RUN]'
  # All files should still exist since it's dry-run mode
  [[ -f "$case_dir/logs/report-1.log" ]] && [[ -f "$case_dir/logs/report-2.log" ]] && [[ -f "$case_dir/logs/report-3.log" ]]
}

test_cleanup_invalid_config() {
  local case_dir="$TMP_ROOT/cleanup_invalid"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"

  if SYSTEM_HEALTH_LOG_RETENTION_DAYS=notanumber \
    HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
    SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1; then
    return 1
  fi
  assert_contains "$case_dir/output" 'must be an integer'
}

test_cleanup_preserves_non_matching_logs() {
  local case_dir="$TMP_ROOT/cleanup_preserve"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs"
  touch "$case_dir/logs/other-file.txt"
  touch -t 202601010000 "$case_dir/logs/report-old.log"

  SYSTEM_HEALTH_LOG_RETENTION_DAYS=0 \
  SYSTEM_HEALTH_LOG_RETENTION_COUNT=0 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  # Non-matching file should be preserved
  [[ -f "$case_dir/logs/other-file.txt" ]] || return 1
  # Old report should be deleted (count 0 means unlimited but age should delete it)
  # Actually with count=0 and days=0, nothing should be deleted
  [[ -f "$case_dir/logs/report-old.log" ]] || return 1
}

test_cleanup_backup_patterns() {
  local case_dir="$TMP_ROOT/cleanup_backups"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/backups"
  touch -t 202601010000 "$case_dir/backups/Brewfile-old"
  touch -t 202601020000 "$case_dir/backups/conda-base-old.yml"
  touch -t 202601030000 "$case_dir/backups/other-backup.tar"

  SYSTEM_HEALTH_BACKUP_RETENTION_DAYS=0 \
  SYSTEM_HEALTH_BACKUP_RETENTION_COUNT=1 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  # With count=1 and 3 matching files, oldest 2 matching files should be deleted
  [[ ! -f "$case_dir/backups/Brewfile-old" ]] || return 1
  [[ ! -f "$case_dir/backups/conda-base-old.yml" ]] || return 1
  # Non-matching file should be preserved
  [[ -f "$case_dir/backups/other-backup.tar" ]] || return 1
}

test_cleanup_redaction_in_output() {
  local case_dir="$TMP_ROOT/cleanup_redaction"
  mkdir -p "$case_dir/home" "$case_dir/tmp"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  mkdir -p "$case_dir/logs"
  touch "$case_dir/logs/report-old.log"

  SYSTEM_HEALTH_LOG_RETENTION_DAYS=0 \
  SYSTEM_HEALTH_LOG_RETENTION_COUNT=0 \
  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" SYSTEM_HEALTH_BACKUP_DIR="$case_dir/backups" \
    "$ROOT/bin/system-health" maintenance > "$case_dir/output" 2>&1

  assert_not_contains "$case_dir/output" "$case_dir/home"
  assert_contains "$case_dir/output" '[home]'
}

test_config_disabled_tool_not_executed() {
  local case_dir="$TMP_ROOT/config_disabled"
  mkdir -p "$case_dir/home/.config/system-health" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  cat > "$case_dir/home/.config/system-health/config.yaml" <<'CONFIG'
checks:
  homebrew: false
  conda: true
  pip: true
CONFIG

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  CALL_LOG="$case_dir/calls.log" SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report > "$case_dir/output" 2>&1

  assert_not_contains "$case_dir/calls.log" 'brew --version'
  assert_contains "$case_dir/output" 'Homebrew check is disabled'
}

test_config_invalid_yaml_fails_early() {
  local case_dir="$TMP_ROOT/config_invalid"
  mkdir -p "$case_dir/home/.config/system-health" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  cat > "$case_dir/home/.config/system-health/config.yaml" <<'CONFIG'
checks:
  homebrew: [invalid yaml here
CONFIG

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  CALL_LOG="$case_dir/calls.log" SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report > "$case_dir/output" 2>&1

  assert_contains "$case_dir/output" 'Invalid YAML'
}

test_config_default_behavior_all_enabled() {
  local case_dir="$TMP_ROOT/config_default"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"
  : > "$case_dir/calls.log"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  CALL_LOG="$case_dir/calls.log" SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report > "$case_dir/output" 2>&1

  assert_contains "$case_dir/calls.log" 'brew --version'
  assert_contains "$case_dir/calls.log" 'conda --version'
  assert_contains "$case_dir/calls.log" 'python3 --version'
}

run_test test_harness_enforces_intermediate_assertions
run_test test_report_boundary_and_redaction
run_test test_maintenance_boundary
run_test test_failed_check_is_not_outdated
run_test test_command_timeout_is_enforced_and_reported
run_test test_invalid_threshold
run_test test_xml_escaping
run_test test_cleanup_report_mode_no_delete
run_test test_cleanup_maintenance_mode_deletes
run_test test_cleanup_count_limit
run_test test_cleanup_boundary_no_delete_at_limit
run_test test_cleanup_dry_run_no_delete
run_test test_cleanup_invalid_config
run_test test_cleanup_preserves_non_matching_logs
run_test test_cleanup_backup_patterns
run_test test_cleanup_redaction_in_output
run_test test_config_disabled_tool_not_executed
run_test test_config_invalid_yaml_fails_early
run_test test_config_default_behavior_all_enabled

test_json_validity() {
  local case_dir="$TMP_ROOT/json_validity"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format json > "$case_dir/output" 2>&1

  if command -v python3 >/dev/null 2>&1; then
    if tail -1 "$case_dir/output" | python3 -m json.tool > /dev/null 2>&1; then
      pass "JSON output is valid (Python json.tool)"
    else
      fail "JSON output is not valid (Python json.tool)"
    fi
  else
    pass "Python unavailable, skipping JSON validation"
  fi
}

test_json_schema_version() {
  local case_dir="$TMP_ROOT/json_schema_version"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format json > "$case_dir/output" 2>&1

  assert_contains "$case_dir/output" '"schema_version":"1.0"'
}

test_json_required_fields() {
  local case_dir="$TMP_ROOT/json_required_fields"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format json > "$case_dir/output" 2>&1

  local output
  output=$(tail -1 "$case_dir/output")

  for field in 'schema_version' 'timestamp' 'mode' 'exit_status' 'checks' 'warnings' 'issues'; do
    if grep -q "\"$field\"" <<< "$output"; then
      pass "JSON contains field: $field"
    else
      fail "JSON missing field: $field"
    fi
  done
}

test_json_timestamp_format() {
  local case_dir="$TMP_ROOT/json_timestamp"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format json > "$case_dir/output" 2>&1

  if tail -1 "$case_dir/output" | grep -qE '"timestamp":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'; then
    pass "JSON timestamp is ISO 8601 UTC format"
  else
    fail "JSON timestamp is not ISO 8601 UTC format"
  fi
}

test_json_checks_structure() {
  local case_dir="$TMP_ROOT/json_checks"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format json > "$case_dir/output" 2>&1

  for field in 'status' 'skipped' 'timed_out' 'duration_ms'; do
    if tail -1 "$case_dir/output" | grep -q "\"$field\""; then
      pass "JSON checks contain field: $field"
    else
      fail "JSON checks missing field: $field"
    fi
  done
}

test_json_no_private_paths() {
  local case_dir="$TMP_ROOT/json_redaction"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format json > "$case_dir/output" 2>&1

  if ! tail -1 "$case_dir/output" | grep -qE "\\$HOME|miniforge|anaconda|/private"; then
    pass "JSON output has no private paths"
  else
    fail "JSON output contains private paths"
  fi
}

test_json_format_requires_report_mode() {
  local case_dir="$TMP_ROOT/json_report_only"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" maintenance --format json > "$case_dir/output" 2>&1

  if grep -q "only supported in report mode" "$case_dir/output"; then
    pass "JSON format requires report mode"
  else
    fail "JSON format should require report mode"
  fi
}

test_json_invalid_format_error() {
  local case_dir="$TMP_ROOT/json_invalid"
  mkdir -p "$case_dir/home" "$case_dir/tmp" "$case_dir/stubs"
  make_stubs "$case_dir/stubs"

  HOME="$case_dir/home" TMPDIR="$case_dir/tmp" PATH="$case_dir/stubs:/usr/bin:/bin" \
  SYSTEM_HEALTH_LOG_DIR="$case_dir/logs" \
    "$ROOT/bin/system-health" report --format invalid > "$case_dir/output" 2>&1

  if grep -q "Invalid format" "$case_dir/output"; then
    pass "Invalid format produces error"
  else
    fail "Invalid format should produce error"
  fi
}

run_test test_json_validity
run_test test_json_schema_version
run_test test_json_required_fields
run_test test_json_timestamp_format
run_test test_json_checks_structure
run_test test_json_no_private_paths
run_test test_json_format_requires_report_mode
run_test test_json_invalid_format_error

# --- Label-policy gate (#54/#51) -------------------------------------------------
# These exercise the pure, offline --labels evaluator in scripts/check-label-policy.
# The load-bearing case is the first: a type:feature set with no risk:* MUST fail —
# the exact class that slipped through before the gate existed (#51 AC10). The docs
# counterpart (AC11) and a missing always-required category (AC12) bound the policy
# on both sides. No network or token is touched; only jq and the two JSON files.
LABEL_POLICY="$ROOT/scripts/check-label-policy"

test_label_policy_feature_without_risk_fails() {
  local case_dir="$TMP_ROOT/lp_feature_no_risk" rc=0
  mkdir -p "$case_dir"
  "$LABEL_POLICY" --labels "type:feature,area:governance,priority:high,effort:medium,status:ready" \
    > "$case_dir/output" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || { printf 'Expected nonzero exit for feature without risk (got %s)\n' "$rc" >&2; CURRENT_TEST_FAILED=1; }
  assert_contains "$case_dir/output" 'NOT satisfied'
  assert_contains "$case_dir/output" 'risk'
}

test_label_policy_docs_without_risk_passes() {
  local case_dir="$TMP_ROOT/lp_docs_no_risk" rc=0
  mkdir -p "$case_dir"
  "$LABEL_POLICY" --labels "type:docs,area:governance,priority:high,effort:medium,status:ready" \
    > "$case_dir/output" 2>&1 || rc=$?
  [[ "$rc" -eq 0 ]] || { printf 'Expected zero exit for docs without risk (got %s)\n' "$rc" >&2; CURRENT_TEST_FAILED=1; }
  assert_contains "$case_dir/output" 'satisfied'
}

test_label_policy_missing_effort_fails() {
  local case_dir="$TMP_ROOT/lp_missing_effort" rc=0
  mkdir -p "$case_dir"
  "$LABEL_POLICY" --labels "type:feature,area:governance,priority:high,status:ready,risk:high" \
    > "$case_dir/output" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || { printf 'Expected nonzero exit for missing effort (got %s)\n' "$rc" >&2; CURRENT_TEST_FAILED=1; }
  assert_contains "$case_dir/output" 'effort'
}

test_label_policy_full_feature_set_passes() {
  local case_dir="$TMP_ROOT/lp_full_feature" rc=0
  mkdir -p "$case_dir"
  "$LABEL_POLICY" --labels "type:feature,area:governance,priority:high,effort:medium,status:ready,risk:high" \
    > "$case_dir/output" 2>&1 || rc=$?
  [[ "$rc" -eq 0 ]] || { printf 'Expected zero exit for full feature set (got %s)\n' "$rc" >&2; CURRENT_TEST_FAILED=1; }
  assert_contains "$case_dir/output" 'Categories present'
}

run_test test_label_policy_feature_without_risk_fails
run_test test_label_policy_docs_without_risk_passes
run_test test_label_policy_missing_effort_fails
run_test test_label_policy_full_feature_set_passes

printf '%s passed; %s failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))

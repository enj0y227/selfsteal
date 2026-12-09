#!/usr/bin/env bash
# ============================================================================
# helpers.sh — tiny home-grown assertion framework. No bats/shunit2
# dependency, in keeping with the project's "minimal external deps" stance
# (selfsteal.sh itself only ever requires curl/wget/git/docker — never a
# scripting-language test runner).
# ============================================================================

TESTS_RUN=0
TESTS_FAILED=0
CURRENT_SUITE=""

suite() {
    CURRENT_SUITE="$1"
    printf '\n\033[1m== %s ==\033[0m\n' "$CURRENT_SUITE"
}

_t_report() {
    local ok="$1" desc="$2" detail="${3:-}"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$ok" = true ]; then
        printf '  \033[0;32mPASS\033[0m  %s\n' "$desc"
    else
        TESTS_FAILED=$((TESTS_FAILED + 1))
        printf '  \033[0;31mFAIL\033[0m  %s\n' "$desc"
        [ -n "$detail" ] && printf '        %s\n' "$detail"
    fi
}

assert_eq() {
    local actual="$1" expected="$2" desc="$3"
    if [ "$actual" = "$expected" ]; then
        _t_report true "$desc"
    else
        _t_report false "$desc" "expected '$expected', got '$actual'"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" desc="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        _t_report true "$desc"
    else
        _t_report false "$desc" "expected to find '$needle'"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" desc="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        _t_report true "$desc"
    else
        _t_report false "$desc" "did NOT expect to find '$needle'"
    fi
}

assert_success() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        _t_report true "$desc"
    else
        _t_report false "$desc" "command failed: $*"
    fi
}

assert_failure() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        _t_report false "$desc" "expected failure, command succeeded: $*"
    else
        _t_report true "$desc"
    fi
}

assert_file_exists() {
    local path="$1" desc="$2"
    if [ -f "$path" ]; then
        _t_report true "$desc"
    else
        _t_report false "$desc" "file not found: $path"
    fi
}

assert_dir_exists() {
    local path="$1" desc="$2"
    if [ -d "$path" ]; then
        _t_report true "$desc"
    else
        _t_report false "$desc" "directory not found: $path"
    fi
}

tests_summary_and_exit() {
    printf '\n\033[1m--------------------------------\033[0m\n'
    printf 'Total: %d   Failed: %d\n' "$TESTS_RUN" "$TESTS_FAILED"
    [ "$TESTS_FAILED" -eq 0 ]
}

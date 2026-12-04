#!/bin/bash
# Functional tests of create.sh against real Borg, inside the test container (see tests/run.sh).
# The "remote" is a local directory: borg reaches it as ssh://… through tests/fake-ssh (borg serve), and so do the
# scripts' own ssh calls; /full is a small tmpfs that fills up.
# Usage: tests/test.sh [test_name...]   (no names: all tests)
set -u

root="$(cd "$(dirname "$0")/.." && pwd)"
work=/tmp/t
passed=0
failed=0
failures=()

# a borg in front of the real one: FAIL_BORG=<subcommand> makes that subcommand fail with exit $FAIL_BORG_CODE
# (default 2); SLOW_BORG=<subcommand> makes it write to stderr, touch $SLOW_BORG_MARK and take 3 s;
# FAKE_BORG_VERSION replaces the output of borg --version
mkdir -p "$work/bin"
cat > "$work/bin/borg" <<'EOF'
#!/bin/sh
if [ -n "${FAIL_BORG:-}" ] && [ "$1" = "$FAIL_BORG" ]; then
    echo "fake borg: injected failure" >&2
    exit "${FAIL_BORG_CODE:-2}"
fi
if [ -n "${SLOW_BORG:-}" ] && [ "$1" = "$SLOW_BORG" ]; then
    echo "fake borg: slow $1 still running" >&2
    touch "$SLOW_BORG_MARK"
    sleep 3
    exit 0
fi
if [ -n "${FAKE_BORG_VERSION:-}" ] && [ "$1" = "--version" ]; then
    echo "$FAKE_BORG_VERSION"
    exit 0
fi
exec /usr/bin/borg "$@"
EOF
chmod +x "$work/bin/borg"
# curl and wget wrappers: log the tool and its arguments (tab separated, newlines as |) to $ARGV_LOG, then run
# the real one; they let the tests check that no token is on a command line
for tool in curl wget; do
    mkdir -p "$work/${tool}bin"
    cat > "$work/${tool}bin/$tool" <<EOF
#!/bin/bash
{ printf '%s' $tool; printf '\t%s' "\$@" | tr '\n' '|'; echo; } >> "\${ARGV_LOG:-/dev/null}"
exec /usr/bin/$tool "\$@"
EOF
    chmod +x "$work/${tool}bin/$tool"
done
# for PATHs without curl, or without curl and wget: links to everything else in /usr/bin
mkdir -p "$work/nocurl" "$work/nohttp"
for f in /usr/bin/*; do
    n=$(basename "$f")
    [ "$n" = curl ] || ln -sf "$f" "$work/nocurl/$n"
    [ "$n" = curl ] || [ "$n" = wget ] || ln -sf "$f" "$work/nohttp/$n"
done
path_without_curl="$work/wgetbin:$work/bin:$work/nocurl"
path_without_http="$work/bin:$work/nohttp"
export PATH="$work/curlbin:$work/wgetbin:$work/bin:$PATH"
# the tests read repositories by local path, the scripts reach them as ssh://…; borg would ask about the move
export BORG_RELOCATED_REPO_ACCESS_IS_OK=yes

# new_case <repo_dir>: fresh source dir, hook markers and config; sets $case_dir and $conf
new_case() {
    case_dir=$(mktemp -d "$work/case.XXXX")
    local repo="$1"
    mkdir -p "$case_dir/src" "$case_dir/marks"
    head -c 100000 /dev/urandom > "$case_dir/src/data.bin"
    conf="$case_dir/case.conf"
    cat > "$conf" <<EOF
export PROJECT_NAME=demo
export CONNECTION_STRING=user@backup.example.com
export REPO_PATH=$repo
export BORG_REPO=ssh://user@backup.example.com$repo
export BORG_PASSPHRASE=test-passphrase
export BORG_RSH="$root/tests/fake-ssh -i /nonexistent/key"
export BORG_KEEP_DAILY=7
export BORG_KEEP_WEEKLY=4
export BORG_KEEP_MONTHLY=6
export EXEC_BEFORE="touch $case_dir/marks/before"
export EXEC_AFTER="touch $case_dir/marks/after"
export EXEC_ON_ERROR='echo "\$BACKUP_STATUS \$BACKUP_ERRORS" > $case_dir/marks/error'
export DIRECTORIES_TO_BACKUP="$case_dir/src"
export PATTERNS_TO_EXCLUDE=""
export HEARTBEAT_URL="$sink/$(basename "$case_dir")/ping"
EOF
    case_url="$sink/$(basename "$case_dir")"
    export ARGV_LOG="$case_dir/argv.log"
}

# set_conf VAR value: override a config variable
set_conf() {
    printf 'export %s=%q\n' "$1" "$2" >> "$conf"
}

# set_conf_array VAR item...: set a config variable to a bash array
set_conf_array() {
    local name=$1
    shift
    {
        printf '%s=(' "$name"
        printf ' %q' "$@"
        printf ' )\n'
    } >> "$conf"
}

# archive_files <repo>: the paths in the repository's first archive
archive_files() {
    local first
    first=$(BORG_PASSPHRASE=test-passphrase borg list --short "$1" 2>/dev/null | head -1)
    BORG_PASSPHRASE=test-passphrase borg list --format '{path}{NL}' "$1::$first" 2>/dev/null
}

# requests <path suffix>: how many requests of this case reached the server with that path
requests() {
    grep -c -F "\"path\": \"/$(basename "$case_dir")$1\"" "$work/http.log" || true
}

heartbeat_pings() { requests /ping; }

# request_json <path suffix> <field>: a field of the JSON body of this case's last request to that path
# (python reads it, so it must be valid JSON); _method and _type give the method and the Content-Type
request_json() {
    python3 -I -c '
import json, sys
log, path, field = sys.argv[1:]
rec = None
for line in open(log, encoding="utf-8"):
    r = json.loads(line)
    if r["path"] == path:
        rec = r
if rec is None:
    sys.exit("no request to " + path)
if field.startswith("_"):
    print(rec[field[1:]])
else:
    v = json.loads(rec["body"])[field]
    print("null" if v is None else v)
' "$work/http.log" "/$(basename "$case_dir")$1" "$2"
}

# no_secret_on_command_line <text>: the text is in no curl/wget command line of this case
no_secret_on_command_line() {
    [ -s "$ARGV_LOG" ] && ! grep -qF -- "$1" "$ARGV_LOG"
}

# run_create: runs create.sh with $conf; sets $rc, output in $case_dir/out and $case_dir/err
run_create() {
    (cd "$case_dir" && "$root/create.sh" case.conf) > "$case_dir/out" 2> "$case_dir/err"
    rc=$?
}

archives() {
    BORG_PASSPHRASE=test-passphrase borg list --short "$1" 2>/dev/null | wc -l
}

check() { # check <description> <command...>
    local what="$1"
    shift
    if ! "$@"; then
        echo "    FAIL: $what"
        case_ok=false
    fi
}

mark() { [ -e "$case_dir/marks/$1" ]; }
# wait_for_mark <name>: wait (up to 30 s) until a hook has left its marker, e.g. before signalling the script
wait_for_mark() {
    local i
    for i in $(seq 1 300); do
        mark "$1" && return 0
        sleep 0.1
    done
    return 1
}
hook_got() { grep -q -- "$1" "$case_dir/marks/error" 2>/dev/null; }
no_mark() { [ ! -e "$case_dir/marks/$1" ]; }
rc_is() { [ "$rc" -eq "$1" ]; }
err_has() { grep -qi -- "$1" "$case_dir/err"; }
eq() { [ "$1" -eq "$2" ]; }
contains() { [[ "$1" == *"$2"* ]]; }
matches() { [[ "$1" =~ $2 ]]; }
not() { ! "$@"; }

test_backup_ok() {
    new_case "$work/repo-ok"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "one archive" eq "$(archives "$work/repo-ok")" 1
    check "EXEC_BEFORE ran" mark before
    check "EXEC_AFTER ran" mark after
    check "EXEC_ON_ERROR did not run" no_mark error
    check "heartbeat pinged once" eq "$(heartbeat_pings)" 1
}

test_prune_frees_space() {
    # three backups of fresh data on the same day, keep-daily 1: two archives are pruned and their space freed
    new_case "$work/repo-compact"
    set_conf BORG_KEEP_DAILY 1
    set_conf BORG_KEEP_WEEKLY 0
    set_conf BORG_KEEP_MONTHLY 0
    local i
    for i in 1 2 3; do
        head -c 3000000 /dev/urandom > "$case_dir/src/data.bin"
        run_create
        check "run $i: exit 0 (got $rc)" rc_is 0
        sleep 1 # archive names have one-second resolution
    done
    check "one archive left" eq "$(archives "$work/repo-compact")" 1
    local kb
    kb=$(du -sk "$work/repo-compact" | cut -f1)
    check "repository holds one backup, not three (${kb} KB)" [ "$kb" -lt 5000 ]
}

test_disk_full() {
    new_case /full/repo
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR ran" mark error
    check "EXEC_ON_ERROR got status and reason" hook_got "^2 borg create failed"
    check "error reported on stderr" err_has "borg create failed"
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_prune_fails() {
    new_case "$work/repo-prune"
    export FAIL_BORG=prune
    run_create
    unset FAIL_BORG
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR ran" mark error
    check "prune failure on stderr" err_has "borg prune failed"
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
    check "EXEC_ON_ERROR got the reason" hook_got "borg prune failed"
}

test_compact_fails() {
    new_case "$work/repo-compact-fails"
    export FAIL_BORG=compact
    run_create
    unset FAIL_BORG
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR ran" mark error
    check "compact failure on stderr" err_has "borg compact failed"
    check "EXEC_ON_ERROR got the reason" hook_got "borg compact failed"
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_ssh_unreachable() {
    new_case "$work/repo-nossh"
    sed -i 's|^export BORG_RSH="|export BORG_RSH="env FAKE_SSH_FAIL=1 |' "$conf"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR ran" mark error
    check "did not try to init a repository" [ ! -e "$work/repo-nossh" ]
    check "EXEC_BEFORE did not run" no_mark before
    check "EXEC_AFTER did not run" no_mark after
    check "EXEC_ON_ERROR got the reason" hook_got "Cannot reach"
}

test_before_fails() {
    new_case "$work/repo-before"
    set_conf EXEC_BEFORE "touch $case_dir/marks/before; false"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "files still backed up" eq "$(archives "$work/repo-before")" 1
    check "EXEC_ON_ERROR got the reason" hook_got "EXEC_BEFORE failed"
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
    check "EXEC_AFTER ran (to undo EXEC_BEFORE)" mark after
}

test_after_runs_on_failure() {
    new_case /full/repo-after
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_AFTER ran (service restarted)" mark after
}

test_after_fails() {
    new_case "$work/repo-afterfails"
    set_conf EXEC_AFTER "false"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR got the reason" hook_got "EXEC_AFTER failed"
}

test_interrupted() {
    new_case "$work/repo-int"
    set_conf EXEC_BEFORE "touch $case_dir/marks/before; sleep 3"
    (cd "$case_dir" && exec "$root/create.sh" case.conf) > "$case_dir/out" 2> "$case_dir/err" &
    local pid=$!
    wait_for_mark before
    kill -TERM "$pid"
    wait "$pid"
    rc=$?
    check "non-zero exit (got $rc)" [ "$rc" -ne 0 ]
    check "EXEC_ON_ERROR got the reason" hook_got "interrupted by a signal"
    check "EXEC_AFTER ran" mark after
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_hangup() {
    new_case "$work/repo-hup"
    set_conf EXEC_BEFORE "touch $case_dir/marks/before; sleep 3"
    (cd "$case_dir" && exec "$root/create.sh" case.conf) > "$case_dir/out" 2> "$case_dir/err" &
    local pid=$!
    wait_for_mark before
    kill -HUP "$pid"
    wait "$pid"
    rc=$?
    check "non-zero exit (got $rc)" [ "$rc" -ne 0 ]
    check "EXEC_ON_ERROR ran" mark error
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_exit_in_hooks() {
    # exit in a hook ends only the hook: exit 0 in EXEC_BEFORE is fine, exit 0 in EXEC_AFTER does not hide errors
    new_case "$work/repo-exit0"
    set_conf EXEC_BEFORE "exit 0"
    run_create
    check "EXEC_BEFORE exit 0: exit 0 (got $rc)" rc_is 0
    check "EXEC_BEFORE exit 0: archive made" eq "$(archives "$work/repo-exit0")" 1

    new_case /full/repo-exit0-after
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf EXEC_AFTER "exit 0"
    run_create
    check "EXEC_AFTER exit 0 after a failure: exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR still ran" hook_got "borg create failed"

    # interrupted: EXEC_AFTER then runs inside the exit trap, where an exit would end the whole script
    new_case "$work/repo-exit0-signal"
    set_conf EXEC_BEFORE "touch $case_dir/marks/before; sleep 3"
    set_conf EXEC_AFTER "exit 0"
    (cd "$case_dir" && exec "$root/create.sh" case.conf) > "$case_dir/out" 2> "$case_dir/err" &
    local pid=$!
    wait_for_mark before
    kill -TERM "$pid"
    wait "$pid"
    rc=$?
    check "interrupted, EXEC_AFTER exit 0: non-zero exit (got $rc)" [ "$rc" -ne 0 ]
    check "interrupted, EXEC_AFTER exit 0: EXEC_ON_ERROR still ran" hook_got "interrupted by a signal"
}

test_broken_stdout_pipe() {
    # stdout piped into a reader that is gone: the run dies of SIGPIPE, and the alert must still go out
    new_case "$work/repo-pipe"
    (cd "$case_dir" && exec "$root/create.sh" case.conf) 2> "$case_dir/err" | true
    rc=${PIPESTATUS[0]}
    check "non-zero exit (got $rc)" [ "$rc" -ne 0 ]
    check "EXEC_ON_ERROR ran" mark error
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_restricted_shell_existing_repo() {
    # a restricted remote shell refusing test (exit 127): the existing repository is used as before
    new_case "$work/repo-restricted"
    run_create
    check "first run: exit 0 (got $rc)" rc_is 0
    sed -i 's|^export BORG_RSH="|export BORG_RSH="env FAKE_SSH_DENY=test FAKE_SSH_DENY_CODE=127 |' "$conf"
    sleep 1
    run_create
    check "second run: exit 0 (got $rc)" rc_is 0
    check "two archives" eq "$(archives "$work/repo-restricted")" 2
}

test_restricted_shell_new_repo() {
    # test and mkdir refused: borg init still creates the repository
    new_case "$work/repo-restricted-new"
    sed -i 's|^export BORG_RSH="|export BORG_RSH="env FAKE_SSH_DENY=test,mkdir |' "$conf"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "one archive" eq "$(archives "$work/repo-restricted-new")" 1
}

test_init_fails() {
    new_case "$work/repo-initfail"
    export FAIL_BORG=init
    run_create
    unset FAIL_BORG
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR got the reason" hook_got "borg init failed"
}

test_heartbeat_ping_fails() {
    # a failed ping is reported, but the backup itself succeeded
    new_case "$work/repo-hbfail"
    set_conf HEARTBEAT_URL "$case_url/fail/ping"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "failed ping on stderr" err_has "could not ping HEARTBEAT_URL"
}

test_stdin_left_alone() {
    # a loop feeding config names on stdin: the script's ssh calls must not eat the rest of that input
    new_case "$work/repo-stdin"
    set_conf MIN_FREE_GB 0.001
    sed -i 's|^export BORG_RSH="|export BORG_RSH="env FAKE_SSH_EAT_STDIN=1 |' "$conf"
    { (cd "$case_dir" && "$root/create.sh" case.conf) > "$case_dir/out" 2> "$case_dir/err"; rc=$?
      cat > "$case_dir/leftover"; } <<< $'next-project.conf\nlast-project.conf'
    check "exit 0 (got $rc)" rc_is 0
    check "the loop's input is still there" grep -q last-project "$case_dir/leftover"
}

test_missing_variable() {
    new_case "$work/repo-novar"
    sed -i '/DIRECTORIES_TO_BACKUP/d' "$conf"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "error on stderr" err_has "DIRECTORIES_TO_BACKUP is not set"
    check "EXEC_ON_ERROR got the reason" hook_got "DIRECTORIES_TO_BACKUP is not set"
    check "EXEC_ON_ERROR ran" mark error
}

test_no_error_hook() {
    new_case /full/repo-nohook
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    sed -i '/EXEC_ON_ERROR/d' "$conf"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "warns that nobody was notified" err_has "nobody was notified"
}

test_error_hook_fails() {
    new_case /full/repo-badhook
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf EXEC_ON_ERROR "false"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "warns that the hook failed" err_has "EXEC_ON_ERROR failed"
}

test_free_space_ok() {
    new_case /full/repo-free-ok
    set_conf MIN_FREE_GB 0.001
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "logs the free space" grep -q "Free space on .* GB" "$case_dir/out"
}

test_free_space_low() {
    # /full is 10 MB, so 0.5 GB is never free: the backup succeeds but the low space is an error
    new_case /full/repo-free-low
    set_conf MIN_FREE_GB 0.5
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "archive was still made" eq "$(archives /full/repo-free-low)" 1
    check "EXEC_ON_ERROR got the reason" hook_got "below MIN_FREE_GB=0.5"
}

test_free_space_unreadable() {
    new_case "$work/repo-nodf"
    set_conf MIN_FREE_GB 1
    sed -i 's|^export BORG_RSH="|export BORG_RSH="env FAKE_SSH_DENY=df |' "$conf"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "archive was still made" eq "$(archives "$work/repo-nodf")" 1
    check "EXEC_ON_ERROR got the reason" hook_got "Cannot read free space"
}

test_free_space_bad_setting() {
    new_case "$work/repo-badmin"
    set_conf MIN_FREE_GB "10GB"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "error names the setting" err_has "MIN_FREE_GB must be a number"
}

test_warning() {
    # a borg warning (exit 1): a backup exists, so the heartbeat is pinged, and EXEC_ON_ERROR reports it
    new_case "$work/repo-warn"
    export FAIL_BORG=create FAIL_BORG_CODE=1
    run_create
    unset FAIL_BORG FAIL_BORG_CODE
    check "exit 1 (got $rc)" rc_is 1
    check "EXEC_ON_ERROR got status 1" hook_got "^1 borg create failed"
    check "heartbeat pinged" eq "$(heartbeat_pings)" 1
}

test_no_heartbeat_on_low_space() {
    new_case /full/repo-hb-low
    set_conf MIN_FREE_GB 0.5
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_no_heartbeat_when_after_fails() {
    new_case "$work/repo-hb-after"
    set_conf EXEC_AFTER "false"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "heartbeat not pinged" eq "$(heartbeat_pings)" 0
}

test_config_syntax_error() {
    new_case "$work/repo-syntax"
    echo 'export EXEC_ON_ERROR="echo oops' >> "$conf"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "error names the syntax error" err_has "Syntax error in case.conf"
    check "no backup made" [ ! -e "$work/repo-syntax" ]
}

test_borg_11_skips_compact() {
    new_case "$work/repo-borg11"
    export FAKE_BORG_VERSION="borg 1.1.18" FAIL_BORG=compact
    run_create
    unset FAKE_BORG_VERSION FAIL_BORG
    check "exit 0 (got $rc)" rc_is 0
}

test_unreadable_borg_version() {
    new_case "$work/repo-borgver"
    export FAKE_BORG_VERSION="something unexpected"
    run_create
    unset FAKE_BORG_VERSION
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_ERROR got the reason" hook_got "Cannot read the borg version"
}

test_repo_path_mismatch() {
    # REPO_PATH not pointing where BORG_REPO does, with the repository already there: carry on as before
    new_case "$work/repo-mismatch"
    run_create
    check "first run: exit 0 (got $rc)" rc_is 0
    set_conf REPO_PATH "$work/elsewhere"
    sleep 1
    run_create
    check "second run: exit 0 (got $rc)" rc_is 0
    check "two archives" eq "$(archives "$work/repo-mismatch")" 2
}

test_patterns_not_globbed() {
    # an exclude pattern must reach borg as it is, even when it matches files where create.sh runs
    new_case "$work/repo-glob"
    touch "$case_dir/x.log"
    echo log > "$case_dir/src/y.log"
    echo keep > "$case_dir/src/z.txt"
    set_conf PATTERNS_TO_EXCLUDE "*.log"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    local listing
    listing=$(archive_files "$work/repo-glob")
    check "y.log excluded" sh -c "! grep -q 'y.log'" <<< "$listing"
    check "z.txt kept" grep -q 'z.txt' <<< "$listing"
}

test_space_separated_lists() {
    # the old one-line form still works: items separated by spaces, directories with globs
    new_case "$work/repo-oldform"
    mkdir -p "$case_dir/src/a" "$case_dir/src/b" "$case_dir/src/c"
    echo 1 > "$case_dir/src/a/1.txt"; echo 2 > "$case_dir/src/b/2.tmp"; echo 3 > "$case_dir/src/c/3.txt"
    set_conf DIRECTORIES_TO_BACKUP "$case_dir/src/a $case_dir/src/b*"
    set_conf PATTERNS_TO_EXCLUDE "*.tmp *.bak"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    local listing
    listing=$(archive_files "$work/repo-oldform")
    check "a/1.txt backed up" grep -q 'a/1.txt' <<< "$listing"
    check "b/ directory included through the glob" grep -q 'src/b$' <<< "$listing"
    check "*.tmp excluded" sh -c "! grep -q '2.tmp'" <<< "$listing"
    check "c/ not included" sh -c "! grep -q 'src/c'" <<< "$listing"
}

test_absolute_config_path() {
    new_case "$work/repo-abs"
    "$root/create.sh" "$conf" > "$case_dir/out" 2> "$case_dir/err"
    rc=$?
    check "exit 0 (got $rc)" rc_is 0
    check "one archive" eq "$(archives "$work/repo-abs")" 1
}

test_hooks_not_from_environment() {
    new_case "$work/repo-env"
    sed -i '/EXEC_BEFORE/d' "$conf"
    EXEC_BEFORE="touch $case_dir/marks/leaked" run_create
    check "exit 0 (got $rc)" rc_is 0
    check "EXEC_BEFORE from the environment did not run" no_mark leaked
}

# set_success_hook: EXEC_ON_SUCCESS writes its status and report to marks/success
set_success_hook() {
    set_conf EXEC_ON_SUCCESS "printf '%s %s\n' \"\$BACKUP_STATUS\" \"\$BACKUP_REPORT\" > $case_dir/marks/success"
}
success_got() { grep -q -- "$1" "$case_dir/marks/success" 2>/dev/null; }

test_success_hook() {
    new_case "$work/repo-success"
    set_success_hook
    set_conf MIN_FREE_GB 0.001
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "EXEC_ON_SUCCESS got status 0 and the result" success_got "^0 ✅ Backup demo on "
    check "report has the archive" success_got "^Archive: demo-"
    check "report has the free space" success_got "^Free on remote: "
    check "report has the duration" success_got "^Took: "
    check "EXEC_ON_ERROR did not run" no_mark error
    check "nothing on stderr" [ ! -s "$case_dir/err" ]
}

test_success_hook_not_on_failure() {
    new_case /full/repo-success
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_success_hook
    set_conf EXEC_ON_ERROR "printf '%s\n' \"\$BACKUP_REPORT\" > $case_dir/marks/error"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "EXEC_ON_SUCCESS did not run" no_mark success
    check "EXEC_ON_ERROR got the report" hook_got "^❌ Backup demo on .*: failed"
    check "report has the reason" hook_got "borg create failed"
}

test_success_hook_not_on_warning() {
    new_case "$work/repo-success-warn"
    set_success_hook
    export FAIL_BORG=create FAIL_BORG_CODE=1
    run_create
    unset FAIL_BORG FAIL_BORG_CODE
    check "exit 1 (got $rc)" rc_is 1
    check "EXEC_ON_SUCCESS did not run" no_mark success
    check "EXEC_ON_ERROR ran" hook_got "^1 borg create failed"
}

test_success_hook_fails() {
    new_case "$work/repo-success-fails"
    set_conf EXEC_ON_SUCCESS "exit 3"
    run_create
    check "exit code unchanged (got $rc)" rc_is 0
    check "failure reported on stderr" err_has "EXEC_ON_SUCCESS failed (exit 3)"
    check "EXEC_ON_ERROR did not run" no_mark error
    check "EXEC_AFTER ran" mark after
}

test_hook_commands_not_logged() {
    # hooks may hold addresses or tokens: the log names the hook but never prints its command
    new_case "$work/repo-hook-log"
    set_conf EXEC_BEFORE "true SECRET-before"
    set_conf EXEC_AFTER "true SECRET-after"
    set_conf EXEC_ON_SUCCESS "true SECRET-success"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "hooks named in the log" grep -q "^Running EXEC_ON_SUCCESS$" "$case_dir/out"
    check "no hook command in the log" not grep -q SECRET "$case_dir/out" "$case_dir/err"
    new_case /full/repo-hook-log
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf EXEC_ON_ERROR "true SECRET-error"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "error hook named in the log" grep -q "^Running EXEC_ON_ERROR$" "$case_dir/out"
    check "no error hook command in the log" not grep -q SECRET "$case_dir/out" "$case_dir/err"
    check "failure report in the log" grep -q "^❌ Backup demo on .*: failed$" "$case_dir/out"
}

test_success_hook_not_from_environment() {
    new_case "$work/repo-success-env"
    EXEC_ON_SUCCESS="touch $case_dir/marks/leaked" run_create
    check "exit 0 (got $rc)" rc_is 0
    check "EXEC_ON_SUCCESS from the environment did not run" no_mark leaked
}

test_stats() {
    # two runs: the second adds and changes a file, and prunes the first archive (keep 1 daily, 0 weekly/monthly)
    new_case "$work/repo-stats"
    set_success_hook
    set_conf BORG_KEEP_DAILY 1
    set_conf BORG_KEEP_WEEKLY 0
    set_conf BORG_KEEP_MONTHLY 0
    # borg's files cache never keeps the file(s) with the newest ctime of a run, so that one counts as added
    # again on the next run; data.bin is older than "newest", so it is known on the second run ("modified")
    echo newest > "$case_dir/src/newest"
    run_create
    check "first run: exit 0 (got $rc)" rc_is 0
    check "first run: all files added" success_got "^Files: 2 (2 added, 0 modified)$"
    check "first run: sizes" success_got "^Size: 100.[0-9]* kB, 100.[0-9]* kB compressed, 100.[0-9]* kB new$"
    check "first run: nothing pruned" success_got "^Pruned: nothing$"
    check "first run: compacted" success_got "^Compacted: [0-9.]* [kMG]\{0,1\}B freed$"
    local first
    first=$(sed -n 's/^Archive: //p' "$case_dir/marks/success")
    sleep 1  # archive names have seconds
    echo changed >> "$case_dir/src/data.bin"
    echo new > "$case_dir/src/new.txt"
    run_create
    check "second run: exit 0 (got $rc)" rc_is 0
    check "second run: new.txt and newest added, data.bin modified" success_got "^Files: 3 (2 added, 1 modified)$"
    check "second run: sizes" success_got "^Size: 100.[0-9]* kB, 100.[0-9]* kB compressed, [0-9.]* [kM]\{0,1\}B new$"
    check "second run: the first archive pruned" success_got "^Pruned: 1 archive (${first}), [0-9.]* [kMG]\{0,1\}B deleted$"
    check "second run: compacted" success_got "^Compacted: [0-9.]* [kMG]\{0,1\}B freed$"
    check "one archive left" eq "$(archives "$work/repo-stats")" 1
    check "no file names in the log" not grep -q "^[AM] " "$case_dir/out"
    check "pruned archives in the log" grep -q "^Pruning archive" "$case_dir/out"
    check "kept archives not in the log" not grep -q "^Keeping" "$case_dir/out"
    check "report at the end of the log" grep -q "^Pruned: 1 archive (${first})" "$case_dir/out"
    check "compact result in the log" grep -q "compaction freed about" "$case_dir/out"
    check "nothing on stderr" [ ! -s "$case_dir/err" ]
}

test_stats_in_webhook() {
    new_case "$work/repo-stats-hook"
    set_conf WEBHOOK_URL "$case_url/hook"
    set_conf NOTIFY_ON always
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "files" [ "$(request_json /hook files)" = 1 ]
    check "files_added" [ "$(request_json /hook files_added)" = 1 ]
    check "files_modified" [ "$(request_json /hook files_modified)" = 0 ]
    check "original_bytes" matches "$(request_json /hook original_bytes)" '^100[0-9]{3}$'
    check "compressed_bytes" matches "$(request_json /hook compressed_bytes)" '^[0-9]+$'
    check "deduplicated_bytes" matches "$(request_json /hook deduplicated_bytes)" '^[0-9]+$'
    check "pruned" [ "$(request_json /hook pruned)" = 0 ]
    check "pruned_bytes" [ "$(request_json /hook pruned_bytes)" = 0 ]
    check "compacted_bytes" matches "$(request_json /hook compacted_bytes)" '^[0-9]+$'
    check "text has the files" contains "$(request_json /hook text)" "Files: 1 (1 added, 0 modified)"
}

test_stats_unknown_on_failure() {
    # borg create fails: no statistics, borg's own error on stderr, the webhook gets null
    new_case /full/repo-stats
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf WEBHOOK_URL "$case_url/hook"
    set_conf EXEC_ON_ERROR "printf '%s\n' \"\$BACKUP_REPORT\" > $case_dir/marks/error"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "no Files line" not hook_got "^Files:"
    check "no Size line" not hook_got "^Size:"
    check "files null" [ "$(request_json /hook files)" = null ]
    check "borg's own error on stderr" err_has "No space left on device"
    check "no file names on stderr" not grep -q "^[AM] " "$case_dir/err"
}

test_borg_messages_on_signal() {
    # a signal during a borg command: what borg wrote so far still reaches stderr, the temporary file is removed
    new_case "$work/repo-slow"
    export SLOW_BORG=create SLOW_BORG_MARK="$case_dir/marks/slow"
    (cd "$case_dir" && TMPDIR="$case_dir" exec "$root/create.sh" case.conf) > "$case_dir/out" 2> "$case_dir/err" &
    local pid=$!
    wait_for_mark slow
    kill -TERM "$pid"
    wait "$pid"
    rc=$?
    unset SLOW_BORG SLOW_BORG_MARK
    check "exit 2 (got $rc)" rc_is 2
    check "borg's message on stderr" err_has "fake borg: slow create still running"
    check "interruption reported" hook_got "interrupted by a signal"
    check "temporary file removed" [ -z "$(find "$case_dir" -maxdepth 1 -name 'borg-backup.*')" ]
}

test_extract_relative_destination() {
    new_case "$work/repo-extract"
    run_create
    local archive
    archive=$(BORG_PASSPHRASE=test-passphrase borg list --short "$work/repo-extract" | head -1)
    mkdir -p "$case_dir/restore"
    (cd "$case_dir" && "$root/extract.sh" case.conf restore "$archive") > "$case_dir/out" 2> "$case_dir/err"
    rc=$?
    check "exit 0 (got $rc)" rc_is 0
    check "restored under the current directory" [ -f "$case_dir/restore$case_dir/src/data.bin" ]
}

test_old_multiline_lists() {
    # lists written over several lines with several items per line, as old configs may have them
    new_case "$work/repo-multiline"
    mkdir -p "$case_dir/src/a" "$case_dir/src/b" "$case_dir/src/c"
    echo 1 > "$case_dir/src/a/1.txt"; echo 2 > "$case_dir/src/b/2.tmp"; echo 3 > "$case_dir/src/c/3.log"
    set_conf DIRECTORIES_TO_BACKUP "$case_dir/src/a $case_dir/src/b
        $case_dir/src/c"
    set_conf PATTERNS_TO_EXCLUDE "*.tmp
        *.bak *.log"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    local listing
    listing=$(archive_files "$work/repo-multiline")
    check "a/1.txt backed up" grep -q 'a/1.txt' <<< "$listing"
    check "c/ backed up" grep -q 'src/c$' <<< "$listing"
    check "*.tmp excluded" sh -c "! grep -q '2.tmp'" <<< "$listing"
    check "*.log excluded" sh -c "! grep -q '3.log'" <<< "$listing"
}

test_old_shell_expansion_in_dirs() {
    # ~, {a,b} and \$VAR in DIRECTORIES_TO_BACKUP were expanded by the old eval, and still are
    new_case "$work/repo-expand"
    local home_dir
    home_dir="$HOME/expand-$(basename "$case_dir")"
    mkdir -p "$home_dir" "$case_dir/src/x" "$case_dir/src/y"
    echo h > "$home_dir/h.txt"; echo x > "$case_dir/src/x/x.txt"; echo y > "$case_dir/src/y/y.txt"
    echo "export CASE_DIR=$case_dir" >> "$conf"
    echo "export DIRECTORIES_TO_BACKUP=\"~/$(basename "$home_dir") \$CASE_DIR/src/{x,y}\"" >> "$conf"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    local listing
    listing=$(archive_files "$work/repo-expand")
    check "~ expanded" grep -q 'h.txt' <<< "$listing"
    check "{x,y} expanded" grep -q 'y/y.txt' <<< "$listing"
}

test_array_lists_with_spaces() {
    new_case "$work/repo-spaces"
    mkdir -p "$case_dir/src/my dir" "$case_dir/src/skip me"
    echo keep > "$case_dir/src/my dir/a.txt"
    echo skip > "$case_dir/src/my dir/b.skip"
    echo skip > "$case_dir/src/skip me/c.txt"
    echo quote > "$case_dir/src/it's.txt"
    set_conf_array DIRECTORIES_TO_BACKUP "$case_dir/src/my dir" "$case_dir/src/skip me" "$case_dir/src/it's.txt"
    set_conf_array PATTERNS_TO_EXCLUDE "*/skip me/*" "*.skip"
    run_create
    check "exit 0 (got $rc)" rc_is 0
    local listing
    listing=$(archive_files "$work/repo-spaces")
    check "file in a dir with a space is backed up" grep -q 'my dir/a.txt' <<< "$listing"
    check "file with a quote is backed up" grep -q "it's.txt" <<< "$listing"
    check "pattern with a space excludes" sh -c "! grep -q 'skip me/c.txt'" <<< "$listing"
    check "second pattern excludes" sh -c "! grep -q 'b.skip'" <<< "$listing"
}

# set_telegram: Telegram settings pointing at the local server
set_telegram() {
    set_conf TELEGRAM_API_URL "$case_url/tg"
    set_conf TELEGRAM_BOT_TOKEN "123456:SECRET-token"
    set_conf TELEGRAM_CHAT_ID "-1001234"
}

test_telegram_on_failure() {
    new_case /full/repo-tg
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_telegram
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "Telegram called once" eq "$(requests /tg/bot123456:SECRET-token/sendMessage)" 1
    check "posted as JSON" [ "$(request_json /tg/bot123456:SECRET-token/sendMessage _type)" = application/json ]
    check "chat id sent" [ "$(request_json /tg/bot123456:SECRET-token/sendMessage chat_id)" = -1001234 ]
    local text
    text=$(request_json /tg/bot123456:SECRET-token/sendMessage text)
    check "text names project and result" contains "$text" "❌ Backup demo on "
    check "text has the reason" contains "$text" "borg create failed"
    check "token not on a command line" no_secret_on_command_line SECRET-token
    check "sent with curl" grep -q '^curl' "$ARGV_LOG"
    check "EXEC_ON_ERROR ran as well" mark error
}

test_telegram_not_on_success() {
    new_case "$work/repo-tg-ok"
    set_telegram
    run_create
    check "exit 0 (got $rc)" rc_is 0
    check "Telegram not called (NOTIFY_ON=errors)" eq "$(requests /tg/bot123456:SECRET-token/sendMessage)" 0
}

test_notify_always() {
    new_case "$work/repo-always"
    set_telegram
    set_conf NOTIFY_ON always
    set_conf MIN_FREE_GB 0.001
    run_create
    check "exit 0 (got $rc)" rc_is 0
    local text
    text=$(request_json /tg/bot123456:SECRET-token/sendMessage text)
    check "success line" contains "$text" "✅ Backup demo on "
    check "archive" contains "$text" "Archive: demo-"
    check "free space" contains "$text" "Free on remote: "
    check "duration" contains "$text" "Took: "
}

test_webhook_json() {
    new_case /full/repo-hook
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf WEBHOOK_URL "$case_url/hook"
    set_conf EXEC_BEFORE 'echo "say \"hi\" C:\\dir" >&2; exit 3'
    sed -i '/EXEC_ON_ERROR/d' "$conf"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "POST" [ "$(request_json /hook _method)" = POST ]
    check "JSON content type" [ "$(request_json /hook _type)" = application/json ]
    check "result failed" [ "$(request_json /hook result)" = failed ]
    check "status 2" [ "$(request_json /hook status)" = 2 ]
    check "project" [ "$(request_json /hook project)" = demo ]
    local errs
    errs=$(request_json /hook errors)
    check "errors list EXEC_BEFORE" contains "$errs" "EXEC_BEFORE failed (exit 3)"
    check "errors list borg create" contains "$errs" "borg create failed"
    check "errors on separate lines" [ "$(printf '%s\n' "$errs" | wc -l)" -ge 2 ]
    check "text for Slack/Mattermost" contains "$(request_json /hook text)" "❌ Backup demo"
    check "content for Discord" contains "$(request_json /hook content)" "❌ Backup demo"
    check "free_gb null when not measured" [ "$(request_json /hook free_gb)" = null ]
    check "webhook URL not on a command line" no_secret_on_command_line "$case_url"
    check "no 'nobody was notified' warning" sh -c "! grep -q 'nobody was notified' '$case_dir/err'"
}

test_webhook_quotes_in_errors() {
    # a reason with quotes and a backslash must still give valid JSON
    new_case "$work/repo-hookq"
    set_conf WEBHOOK_URL "$case_url/hook"
    set_conf MIN_FREE_GB 1
    sed -i 's|^export BORG_RSH="|export BORG_RSH="env FAKE_SSH_DENY=df |' "$conf"
    set_conf CONNECTION_STRING 'user@host "q" \back'
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "errors survive JSON with quotes and backslash" contains "$(request_json /hook errors)" 'user@host "q" \back'
}

test_notification_fails() {
    new_case /full/repo-hookfail
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf WEBHOOK_URL "$case_url/fail/hook"
    run_create
    check "exit 2 (got $rc)" rc_is 2
    check "the server got it (curl retries on 500)" [ "$(requests /fail/hook)" -ge 1 ]
    check "failed notification on stderr" err_has "could not send the WEBHOOK_URL notification"
}

test_wget_without_curl() {
    # no curl: GNU wget sends the same requests, URLs on stdin
    new_case /full/repo-wget
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_telegram
    set_conf WEBHOOK_URL "$case_url/hook"
    PATH="$path_without_curl" run_create
    check "exit 2 (got $rc)" rc_is 2
    check "sent with wget" grep -q '^wget' "$ARGV_LOG"
    check "curl not used" sh -c "! grep -q '^curl' '$ARGV_LOG'"
    check "Telegram JSON" contains "$(request_json /tg/bot123456:SECRET-token/sendMessage text)" "borg create failed"
    check "Telegram content type" [ "$(request_json /tg/bot123456:SECRET-token/sendMessage _type)" = application/json ]
    check "webhook JSON" [ "$(request_json /hook result)" = failed ]
    check "token not on a command line" no_secret_on_command_line SECRET-token
    check "webhook URL not on a command line" no_secret_on_command_line "$case_url"

    new_case "$work/repo-wget-ok"
    PATH="$path_without_curl" run_create
    check "success: exit 0 (got $rc)" rc_is 0
    check "success: heartbeat pinged with wget (GET)" [ "$(request_json /ping _method)" = GET ]
}

test_wget_failure_reported() {
    new_case /full/repo-wgetfail
    head -c 20000000 /dev/urandom > "$case_dir/src/data.bin"
    set_conf WEBHOOK_URL "$case_url/fail/hook"
    PATH="$path_without_curl" run_create
    check "exit 2 (got $rc)" rc_is 2
    check "failed notification on stderr" err_has "could not send the WEBHOOK_URL notification"
}

test_no_http_client() {
    new_case "$work/repo-nohttp"
    set_conf WEBHOOK_URL "$case_url/hook"
    PATH="$path_without_http" run_create
    check "exit 2 (got $rc)" rc_is 2
    check "error names both tools" err_has "neither curl nor GNU wget is installed"
}

test_notification_bad_settings() {
    new_case "$work/repo-badnotify"
    set_conf TELEGRAM_BOT_TOKEN "123:abc"
    run_create
    check "token without chat id: exit 2 (got $rc)" rc_is 2
    check "token without chat id: named" err_has "TELEGRAM_CHAT_ID is not"
    new_case "$work/repo-badnotify2"
    set_conf NOTIFY_ON sometimes
    run_create
    check "bad NOTIFY_ON: exit 2 (got $rc)" rc_is 2
    check "bad NOTIFY_ON: named" err_has "NOTIFY_ON must be errors or always"
}

rm -rf "$work"/case.* "$work"/repo-* /full/* "$work/http.log" 2>/dev/null
mkdir -p "$work" "$HOME"

# the local HTTP server for heartbeat and notifications
sink=http://127.0.0.1:18080
python3 -I "$root/tests/http-sink.py" 18080 "$work/http.log" &
sink_pid=$!
trap 'kill "$sink_pid" 2>/dev/null' EXIT
for _ in $(seq 1 50); do
    /usr/bin/curl -fs -o /dev/null "$sink/ready" && break
    sleep 0.1
done

if [ $# -gt 0 ]; then
    tests=("$@")
else
    mapfile -t tests < <(declare -F | awk '{print $3}' | grep '^test_')
fi

for t in "${tests[@]}"; do
    rm -rf /full/* 2>/dev/null
    case_ok=true
    echo "== $t"
    "$t"
    if $case_ok; then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
        failures+=("$t")
        echo "    --- stdout:"; sed 's/^/    /' "$case_dir/out" | tail -15
        echo "    --- stderr:"; sed 's/^/    /' "$case_dir/err" | tail -15
    fi
done

echo
echo "passed: $passed, failed: $failed${failures[*]:+ (${failures[*]})}"
[ "$failed" -eq 0 ]

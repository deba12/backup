#!/bin/bash
# shellcheck disable=SC2317  # the functions called only from the exit trap look unreachable to it

dirname="$(dirname "$0")";

status=0   # highest exit code so far, borg's convention: 0 ok, 1 warning, 2 error
errors=""  # one line per failed step, passed to EXEC_ON_ERROR as BACKUP_ERRORS

# step_failed <exit code> <message>: report a failed step on stderr and remember it
step_failed() {
    local code=$1
    shift
    errors="${errors}$* (exit ${code})"$'\n'
    if [ "$code" -gt "$status" ]; then
        status=$code
    fi
    echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: $* (exit ${code})" >&2
}

# run_after: runs EXEC_AFTER once, if EXEC_BEFORE was started; it gets BACKUP_STATUS
after_pending=false
run_after() {
    if ! $after_pending; then
        return
    fi
    after_pending=false
    if [ -n "${EXEC_AFTER:-}" ]; then
        echo "Executing after backup: ${EXEC_AFTER}"
        export BACKUP_STATUS=$status
        ( eval "$EXEC_AFTER" )
        local after_exit=$?
        if [ "$after_exit" -ne 0 ]; then
            step_failed 2 "EXEC_AFTER failed"
        fi
        echo "Done executing after backup"
    fi
}

# config_list <VAR> <dirs|patterns>: the items of a list setting into $list[]
#   a bash array: its items as they are (for items containing spaces)
#   a string: split on whitespace; for dirs with the shell expansion the old versions applied (~, {a,b}, $VAR,
#   globs, quotes), for patterns with none (they go to borg as written)
config_list() {
    local name=$1 mode=$2
    list=()
    if [[ "$(declare -p "$name" 2>/dev/null)" =~ ^declare\ -[a-zA-Z]*a ]]; then
        local -n items=$name
        list=("${items[@]}")
    elif [ "$mode" = dirs ]; then
        eval "list=( ${!name} )"
    else
        read -r -d '' -a list <<< "${!name}"
    fi
}

# used by include.sh for configuration errors
die() {
    step_failed 2 "$*"
    exit 2
}

finished=false  # set at the very end; an exit before that is never a success
started=$SECONDS
archive_name=""  # set once borg create made an archive (also with warnings)
free_gb=""       # set by the MIN_FREE_GB check

# http_request <url> [<json body>]: GET, or POST of a JSON body, with curl or GNU wget ($http_client, chosen
# in include.sh). The URL goes in on stdin (curl -K -, wget -i -), so tokens in it do not show in the process list.
http_request() {
    local url=$1 body=${2-}
    local post=()
    case "$http_client" in
        curl)
            if [ -n "$body" ]; then
                post=(-H 'Content-Type: application/json' --data-binary "$body")
            fi
            printf 'url = "%s"\n' "$url" | curl -fsS -m 30 --retry 3 -o /dev/null "${post[@]}" -K -
            ;;
        wget)
            if [ -n "$body" ]; then
                post=(--header 'Content-Type: application/json' --post-data "$body")
            fi
            printf '%s\n' "$url" | wget -q -O /dev/null -T 30 -t 3 "${post[@]}" -i -
            ;;
        *)
            return 1
            ;;
    esac
}

# json_string <text>: the text as a JSON string
json_string() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\n'/\\n}
    s=${s//$'\r'/\\r}
    s=${s//$'\t'/\\t}
    s=$(printf '%s' "$s" | tr -d '\000-\010\013\014\016-\037')
    printf '"%s"' "$s"
}

# report_text: sets $result (ok, warnings, failed), $host and $report, the human-readable result that goes to
# Telegram, the webhook and the hooks (BACKUP_REPORT)
report_text() {
    local icon text
    case "$status" in
        0) result=ok; icon="✅" ;;
        1) result=warnings; icon="⚠️" ;;
        *) result=failed; icon="❌" ;;
    esac
    host=$(hostname)
    text="${icon} Backup ${PROJECT_NAME:-?} on ${host}: ${result}"
    if [ -n "$archive_name" ]; then
        text="${text}"$'\n'"Archive: ${archive_name}"
    fi
    if [ -n "$free_gb" ]; then
        text="${text}"$'\n'"Free on remote: ${free_gb} GB"
    fi
    text="${text}"$'\n'"Took: $((SECONDS - started)) s"
    if [ -n "$errors" ]; then
        text="${text}"$'\n\n'"${errors%$'\n'}"
    fi
    report=$text
}

# notify: the result to Telegram and/or WEBHOOK_URL; with NOTIFY_ON=errors (default) only warnings and errors.
# Needs report_text first. Returns 1 when a notification could not be sent.
notify() {
    if [ -z "${TELEGRAM_BOT_TOKEN:-}${WEBHOOK_URL:-}" ]; then
        return 0
    fi
    if [ "$status" -eq 0 ] && [ "${NOTIFY_ON:-errors}" != always ]; then
        return 0
    fi
    local text=$report sent=0
    if [ -n "${TELEGRAM_BOT_TOKEN:-}" ]; then
        local message
        message="{\"chat_id\":$(json_string "$TELEGRAM_CHAT_ID"),\"text\":$(json_string "${text:0:4000}")}"
        if ! http_request "${TELEGRAM_API_URL}/bot${TELEGRAM_BOT_TOKEN}/sendMessage" "$message"; then
            echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: could not send the Telegram notification" >&2
            sent=1
        fi
    fi
    if [ -n "${WEBHOOK_URL:-}" ]; then
        local json
        json="{\"text\":$(json_string "$text"),\"content\":$(json_string "${text:0:2000}")"
        json="${json},\"project\":$(json_string "${PROJECT_NAME:-}"),\"host\":$(json_string "$host")"
        json="${json},\"status\":${status},\"result\":$(json_string "$result")"
        json="${json},\"errors\":$(json_string "${errors%$'\n'}"),\"archive\":$(json_string "$archive_name")"
        json="${json},\"free_gb\":${free_gb:-null},\"duration_s\":$((SECONDS - started))}"
        if ! http_request "$WEBHOOK_URL" "$json"; then
            echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: could not send the WEBHOOK_URL notification" >&2
            sent=1
        fi
    fi
    return "$sent"
}

# runs on every exit, including errors in include.sh and signals: any failure runs EXEC_ON_ERROR, a run that
# got to the end without errors or warnings runs EXEC_ON_SUCCESS
on_exit() {
    local code=$?
    trap - EXIT INT TERM HUP QUIT
    trap '' PIPE  # stdout may be a broken pipe: writes then fail instead of killing the alert
    if [ "$code" -gt "$status" ]; then
        status=$code
    fi
    if ! $finished && [ -z "$errors" ]; then
        # an exit before the end that reported nothing (an exit in a hook, a signal bash does not pass on)
        step_failed 2 "Backup stopped before the end (exit ${code})"
    fi
    run_after
    if $finished && [ "$status" -le 1 ] && [ -n "${HEARTBEAT_URL:-}" ]; then
        # pinged when the run got to the end and a backup was made (warnings included: EXEC_ON_ERROR reports
        # those); the monitoring service alerts when the pings stop
        if ! http_request "$HEARTBEAT_URL"; then
            echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: could not ping HEARTBEAT_URL" >&2
        fi
    fi
    report_text
    export BACKUP_STATUS=$status BACKUP_ERRORS=$errors BACKUP_REPORT=$report
    if $finished && [ "$status" -eq 0 ] && [ -n "${EXEC_ON_SUCCESS:-}" ]; then
        echo "Executing on success: ${EXEC_ON_SUCCESS}"
        ( eval "$EXEC_ON_SUCCESS" )
        local success_exit=$?
        if [ "$success_exit" -ne 0 ]; then
            echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: EXEC_ON_SUCCESS failed (exit ${success_exit})" >&2
        fi
        echo "Done executing on success"
    fi
    if [ "$status" -ne 0 ]; then
        if [ -n "${EXEC_ON_ERROR:-}" ]; then
            echo "Executing on error: ${EXEC_ON_ERROR}"
            ( eval "$EXEC_ON_ERROR" )
            local hook_exit=$?
            if [ "$hook_exit" -ne 0 ]; then
                echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: EXEC_ON_ERROR failed (exit ${hook_exit})," \
                    "nobody may have been notified" >&2
            fi
            echo "Done executing after error"
        elif [ -z "${TELEGRAM_BOT_TOKEN:-}${WEBHOOK_URL:-}" ]; then
            echo "$(date '+%F %T') ${PROJECT_NAME:-backup}: neither EXEC_ON_ERROR nor a notification is set," \
                "nobody was notified of this failure" >&2
        fi
    fi
    notify
    exit "$status"
}
trap on_exit EXIT
trap 'step_failed 2 "Backup interrupted by a signal"; exit 2' INT TERM HUP QUIT PIPE

. "$dirname/include.sh"

NOW=$(date +"%Y%m%d-%H%M%S");


# ssh returns the remote command's exit code (test: 1 = no repository yet) or 255 when ssh itself fails.
# Anything but 255 goes to init: a restricted shell may refuse test or mkdir, and borg init copes with an
# existing repository. ssh gets /dev/null as stdin so it cannot eat the input of a loop calling this script.
${BORG_RSH} "${CONNECTION_STRING}" test -e "${REPO_PATH}/config" < /dev/null
repo_check=$?
if [ "$repo_check" -eq 255 ]; then
    die "Cannot reach ${CONNECTION_STRING} over ssh (exit ${repo_check})"
elif [ "$repo_check" -ne 0 ]; then
    echo "Init repository in directory ${REPO_PATH}"
    if ! ${BORG_RSH} "${CONNECTION_STRING}" mkdir -p "${REPO_PATH}" < /dev/null; then
        echo "Could not run mkdir -p ${REPO_PATH} on ${CONNECTION_STRING}, leaving it to borg init"
    fi
    if ! init_out=$(borg init --encryption repokey 2>&1); then
        if [[ "$init_out" == *"already exists"* ]]; then
            # REPO_PATH does not point where BORG_REPO does; the repository is there, so go on
            echo "Repository already exists at ${BORG_REPO} (check that REPO_PATH matches it)"
        else
            printf '%s\n' "$init_out" >&2
            die "borg init failed"
        fi
    else
        printf '%s\n' "$init_out"
    fi
elif [ "$repo_check" -ne 0 ]; then
    die "Cannot check the repository on ${CONNECTION_STRING} over ssh (exit ${repo_check})"
fi

echo "Starting backup"
create_cmd=(borg create --compression "${BORG_COMPRESSION}" --exclude-caches)

config_list PATTERNS_TO_EXCLUDE patterns
for pattern in "${list[@]}"; do
    create_cmd+=(--exclude "$pattern")
done

create_cmd+=("::${PROJECT_NAME}-${NOW}")

config_list DIRECTORIES_TO_BACKUP dirs
create_cmd+=("${list[@]}")

echo "${create_cmd[*]}"

after_pending=true
before_exit=0
if [ -n "${EXEC_BEFORE}" ]; then
    echo "Executing before backup: ${EXEC_BEFORE}"
    ( eval "$EXEC_BEFORE" )
    before_exit=$?
    echo "Done executing before backup"
fi

if [ "$before_exit" -ne 0 ]; then
    # the files are still backed up, but the run counts as failed
    step_failed 2 "EXEC_BEFORE failed (exit ${before_exit})"
fi

"${create_cmd[@]}"
backup_exit=$?
if [ "$backup_exit" -le 1 ]; then
    archive_name="${PROJECT_NAME}-${NOW}"
fi
if [ "$backup_exit" -ne 0 ]; then
    step_failed "$backup_exit" "borg create failed"
else
    echo "Backup finished successfully"
fi

run_after

echo "Pruning repository"

prune_cmd=(borg prune --glob-archives "${PROJECT_NAME}-*" --keep-daily "${BORG_KEEP_DAILY}")

if [ "$BORG_KEEP_WEEKLY" -gt 0 ]; then
    prune_cmd+=(--keep-weekly "${BORG_KEEP_WEEKLY}")
fi
if [ "$BORG_KEEP_MONTHLY" -gt 0 ]; then
    prune_cmd+=(--keep-monthly "${BORG_KEEP_MONTHLY}")
fi

echo "${prune_cmd[*]}"
"${prune_cmd[@]}"
prune_exit=$?
if [ "$prune_exit" -ne 0 ]; then
    step_failed "$prune_exit" "borg prune failed"
fi

# Since borg 1.2, prune only marks archives as deleted; compact frees the space (borg 1.1 has no compact)
borg_version=$(borg --version 2>/dev/null | awk '{print $2}')
if ! [[ "$borg_version" =~ ^[0-9]+\.[0-9]+ ]]; then
    step_failed 2 "Cannot read the borg version (\"$(borg --version 2>&1 | head -1)\"), repository not compacted"
elif [ "$(printf '%s\n%s\n' 1.2 "$borg_version" | sort -V | head -1)" = 1.2 ]; then
    echo "Compacting repository"
    borg compact
    compact_exit=$?
    if [ "$compact_exit" -ne 0 ]; then
        step_failed "$compact_exit" "borg compact failed"
    fi
fi

# Free space on the remote, after compact; below MIN_FREE_GB is an error, so it is reported before the disk fills up
if [ -n "${MIN_FREE_GB}" ]; then
    df_out=$(${BORG_RSH} "${CONNECTION_STRING}" df -Pk "${REPO_PATH}" < /dev/null)
    df_exit=$?
    free_kb=$(printf '%s\n' "$df_out" | awk 'NR == 2 { print $4 }')
    if [ "$df_exit" -ne 0 ] || ! [[ "$free_kb" =~ ^[0-9]+$ ]]; then
        step_failed 2 "Cannot read free space on ${CONNECTION_STRING} (df -Pk ${REPO_PATH})"
    else
        free_gb=$(awk -v kb="$free_kb" 'BEGIN { printf "%.2f", kb / 1048576 }')
        echo "Free space on ${CONNECTION_STRING}: ${free_gb} GB"
        if awk -v kb="$free_kb" -v min="$MIN_FREE_GB" 'BEGIN { exit !(kb < min * 1048576) }'; then
            step_failed 2 "Only ${free_gb} GB free on ${CONNECTION_STRING}, below MIN_FREE_GB=${MIN_FREE_GB}"
        fi
    fi
fi

finished=true

if [ "$status" -eq 0 ]; then
    echo "${PROJECT_NAME} - Backup, prune and compact finished successfully"
elif [ "$status" -eq 1 ]; then
    echo "${PROJECT_NAME} - finished with warnings"
else
    echo "${PROJECT_NAME} - finished with errors"
fi

echo "Done"

exit "$status"

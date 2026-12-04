
# shellcheck shell=bash
# Sourced by the other scripts, after they set $dirname (the directory of the calling script).
# shellcheck disable=SC2154

# callers may define die() (create.sh does, so that configuration errors run EXEC_ON_ERROR)
if ! declare -F die > /dev/null; then
    die() {
        echo "$*" >&2
        exit 2
    }
fi

# cleanup first
unset PROJECT_NAME
unset CONNECTION_STRING
unset REPO_PATH
unset DIRECTORIES_TO_BACKUP
unset PATTERNS_TO_EXCLUDE
unset BORG_REPO
unset BORG_PASSPHRASE
unset BORG_RSH
unset BORG_KEEP_DAILY
unset BORG_KEEP_WEEKLY
unset BORG_KEEP_MONTHLY
unset BORG_COMPRESSION
unset MIN_FREE_GB
unset HEARTBEAT_URL
unset NOTIFY_ON
unset TELEGRAM_BOT_TOKEN
unset TELEGRAM_CHAT_ID
unset WEBHOOK_URL
unset TELEGRAM_API_URL
unset EXEC_BEFORE
unset EXEC_AFTER
unset EXEC_ON_ERROR
unset EXEC_ON_SUCCESS

if [ ! "$1" ]; then
    die "Missing first argument - project conf"
fi

# the config: an absolute path, else relative to the current directory, else to the script's directory
if [[ "$1" == /* ]]; then
    config_file="$1"
elif [ -r "./$1" ]; then
    config_file="./$1"
else
    config_file="${dirname}/$1"
fi
if [ ! -r "$config_file" ]; then
    die "File $1 does not exist or is not readable"
fi
if ! bash -n "$config_file"; then
    die "Syntax error in $1"
fi
# shellcheck disable=SC1090
. "$config_file"

borg=$(which borg)
if [ -z "$borg" ]; then
    die "borg is not installed"
fi

# check config variables

if [ ! "$PROJECT_NAME" ]; then
    filename="$(basename "$1")"
    export PROJECT_NAME="${filename%.*}"
fi

if [ ! "$CONNECTION_STRING" ]; then
    die "CONNECTION_STRING is not set"
fi

if [ ! "$REPO_PATH" ]; then
    die "REPO_PATH is not set"
fi

if [ ! "$BORG_REPO" ]; then
    die "BORG_REPO is not set"
fi

if [ ! "$BORG_PASSPHRASE" ]; then
    die "BORG_PASSPHRASE is not set"
fi

if [ ! "$DIRECTORIES_TO_BACKUP" ]; then
    die "DIRECTORIES_TO_BACKUP is not set"
fi

if [ ! "$PATTERNS_TO_EXCLUDE" ]; then
    export PATTERNS_TO_EXCLUDE=""
fi

if [ ! "$BORG_RSH" ]; then
    export BORG_RSH="ssh -i ~/.ssh/id_rsa"
fi

if [ ! "$BORG_KEEP_DAILY" ]; then
    export BORG_KEEP_DAILY=7
fi

if [ ! "$BORG_KEEP_WEEKLY" ]; then
    export BORG_KEEP_WEEKLY=4
fi

if [ ! "$BORG_KEEP_MONTHLY" ]; then
    export BORG_KEEP_MONTHLY=6
fi

if [ ! "$BORG_COMPRESSION" ]; then
    export BORG_COMPRESSION="zstd"
fi

if [ -n "${MIN_FREE_GB:-}" ] && ! [[ "$MIN_FREE_GB" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    die "MIN_FREE_GB must be a number of GB, got: ${MIN_FREE_GB}"
fi
export MIN_FREE_GB="${MIN_FREE_GB:-}"

# the HTTP client for heartbeat and notifications: curl, else GNU wget (busybox wget lacks -i and -t)
http_client=""
if command -v curl > /dev/null; then
    http_client=curl
elif command -v wget > /dev/null && wget --version 2> /dev/null | grep -q 'GNU Wget'; then
    http_client=wget
fi
if [ -n "${HEARTBEAT_URL:-}${TELEGRAM_BOT_TOKEN:-}${WEBHOOK_URL:-}" ] && [ -z "$http_client" ]; then
    die "HEARTBEAT_URL, TELEGRAM_BOT_TOKEN or WEBHOOK_URL is set but neither curl nor GNU wget is installed"
fi
export TELEGRAM_API_URL="${TELEGRAM_API_URL:-https://api.telegram.org}"

if [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
    die "TELEGRAM_BOT_TOKEN is set but TELEGRAM_CHAT_ID is not"
fi

case "${NOTIFY_ON:=errors}" in
    errors|always) ;;
    *) die "NOTIFY_ON must be errors or always, got: ${NOTIFY_ON}" ;;
esac
export NOTIFY_ON

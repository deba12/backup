# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A few Bash wrappers around [BorgBackup](https://www.borgbackup.org/) that back up directories to a remote
Borg repository over SSH, driven by one shell config file per project. No build step.

## Tests

Functional tests (`tests/test.sh`) run `create.sh` and `extract.sh` against real Borg 1.2 in a capped Docker
container (`tests/run.sh` builds the `test-borgscripts` image on first use and applies the usual limits).
`tests/fake-ssh` stands in for ssh: it drops the host and runs the remote command locally
(`FAKE_SSH_FAIL=1` = unreachable host, `FAKE_SSH_DENY=<cmd>` = restricted shell refusing a command). A wrapper
`borg` fails a chosen subcommand with `FAIL_BORG=<subcommand>`. Heartbeat and notifications go with the real
curl or wget to `tests/http-sink.py`, a local HTTP server that logs each request (paths with `/fail` get 500);
`request_json` reads what arrived, wrappers log the tools' command lines, and `path_without_curl` /
`path_without_http` hide the tools. `/full` is a 10 MB tmpfs for full-disk cases. Borg reaches the test repositories as `ssh://…` through
`fake-ssh` and `borg serve`; the tests read them by local path (`BORG_RELOCATED_REPO_ACCESS_IS_OK=yes`).

```shell
tests/run.sh                                         # all functional tests
tests/run.sh functional test_disk_full test_after_fails   # chosen tests
tests/run.sh lint                                    # ShellCheck over all scripts
```

Every behaviour of `create.sh` around failures has a test; add one with each change.

This repo deliberately uses its own small image (`tests/Dockerfile`) and runner instead of the shared `test-php`
image and its `run.sh`, which have no Borg; the runner applies the same caps, `test-` naming and two-container
limit. The user chose this exception; keep it.

## Usage

Every script takes the project config as its first argument:

```shell
./create.sh project.conf                  # backup, prune, compact, free-space check
./list.sh project.conf                    # borg list
./extract.sh project.conf <dest> <archive>
./key-export.sh project.conf              # borg key export (repokey backup)
```

`example.conf` is the template and documents every variable. It ends with `echo "Remove me"; exit 2` on
purpose, so an unedited copy refuses to run.

## How the scripts fit together

- **`include.sh` is sourced, never run.** Each entry script sets `dirname="$(dirname "$0")"` and then sources
  it. It unsets all config variables (so nothing leaks in from the environment), sources the config (absolute
  path, else relative to the current directory, else to the script's directory), checks that `borg` is
  installed, validates the variables and fills in defaults. A new config variable needs a line in its `unset`
  block, a default or check there, and an entry in `example.conf`.
- **Errors go through `die`.** `include.sh` defines a plain `die` (stderr, exit 2) only if the caller has not;
  `create.sh` defines its own so that configuration errors also reach `EXEC_ON_ERROR`.
- **`create.sh` failure handling is the core of this repo** (a full remote disk once went unnoticed for months):
  - `step_failed <code> <message>` writes a timestamped line to stderr, appends to `$errors` and raises
    `$status` (Borg's convention: 0 ok, 1 warning, 2 error). Every failing step must call it.
  - One `EXIT` trap (`on_exit`) handles every way out, including `die` and signals (INT TERM HUP QUIT PIPE):
    it runs `EXEC_AFTER` if still pending, pings `HEARTBEAT_URL` only when `finished=true` (set at the very
    end of the script) and `$status` ≤ 1, otherwise runs `EXEC_ON_ERROR` with
    `BACKUP_STATUS`/`BACKUP_ERRORS`/`BACKUP_REPORT` (after a clean finish `EXEC_ON_SUCCESS` instead), then
    `notify` (Telegram and/or a JSON POST to `WEBHOOK_URL`; on success only with `NOTIFY_ON=always`). Hook or notification failures are reported on stderr.
  - All HTTP goes through `http_request <url> [json]`: curl, else GNU wget (`$http_client`, chosen in
    `include.sh`; busybox wget lacks `-i`/`-t`). URLs that may hold secrets (heartbeat, Telegram token,
    webhook) go in on stdin (`curl -K -`, `wget -i -`), never on a command line; the tests check that.
    Telegram is sent as JSON so wget needs no URL-encoding. JSON is built with `json_string`. An exit before the end
    that reported nothing (e.g. `exit 0` in a hook) is itself an error.
  - `EXEC_AFTER` runs once whenever `EXEC_BEFORE` was started, also after failures (it restarts services);
    a failing `EXEC_BEFORE` is an error but the backup still runs.
  - Hook commands are never echoed (only "Running EXEC_…"): they may hold mail addresses or tokens, and stdout
    is a log file. The report itself is printed at the end of every run.
  - Hooks run in a subshell (`( eval … )`), so an `exit` in a hook ends only the hook; inside the exit trap it
    would otherwise end the script with the hook's code. `on_exit` ignores SIGPIPE so a broken stdout cannot
    kill the alert.
  - `include.sh` checks the config with `bash -n` before sourcing it; an unreadable `borg --version` is an
    error (compact would silently be skipped).
- **Repository check:** `${BORG_RSH} ${CONNECTION_STRING} test -e ${REPO_PATH}/config` over SSH (deliberately
  not `borg check`, far too slow). Only 255 (ssh failed) is an error; any other non-zero goes to `mkdir -p` +
  `borg init --encryption repokey`, because a restricted remote shell may refuse `test` or `mkdir`. Direct
  ssh calls take `< /dev/null`, so they cannot eat the stdin of a loop that calls the script. `BORG_RSH` is thus used both by Borg and
  directly as an ssh command line, as is `df -Pk ${REPO_PATH}` for the `MIN_FREE_GB` check. If `borg init`
  says the repository already exists (REPO_PATH not matching BORG_REPO), the run goes on, as it always did. `BORG_REPO` is
  what Borg itself uses, so commands use the `::archive` shorthand.
- **Statistics come from borg's own output.** `borg create --json --list --filter=AM` (stdout: JSON read with
  `json_number`; stderr: `A`/`M` lines counted), `borg prune --list --stats` and `borg compact --info` (the
  "compaction freed about" line comes from the remote, prefixed `Remote:` and ending in `\r`). Their stderr
  goes to a temporary file (`$borg_err`, removed in `on_exit`); `show_borg_err <regex>` then sends the
  command's report lines to stdout, drops the file lists and passes everything else (warnings, errors) to
  stderr, so cron still mails real problems. If a signal ends the script mid-command, `on_exit` shows what was
  captured. The formats match borg 1.1 to 1.4. Borg commands get `< /dev/null`, so a question cannot wait unseen.
- **Commands are arrays, never `eval`ed strings.** Only the user hooks are `eval`ed (configs are trusted
  code), and `config_list` evaluates a string `DIRECTORIES_TO_BACKUP` the way old versions did (`~`, `$VAR`,
  `{a,b}`, globs, quotes), so existing configs keep working. `PATTERNS_TO_EXCLUDE` strings are split on
  whitespace and never expanded (an old unquoted loop glob-expanded them against the current directory).
  Either setting may be a bash array for items with spaces.
- **Archives are named `${PROJECT_NAME}-YYYYmmdd-HHMMSS`** and prune uses `--glob-archives
  '${PROJECT_NAME}-*'`, so several projects can share one repository. A keep-weekly or keep-monthly of `0`
  omits that option. `borg compact` follows prune on Borg ≥ 1.2, where prune alone frees no space.

## Other files

- `vzborg.sh` (on the `vzborg` branch) is a standalone third-party Proxmox (vzdump + Borg) tool. Nothing else
  here uses it, and it reads its own config from `/etc/vzborg/`.

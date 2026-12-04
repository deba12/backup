# Borg backup automation

## Installation
```shell
apt-get update
apt-get --no-install-recommends install borgbackup curl   # or wget: notifications use curl, else GNU wget
```

## Configuration
* If you don't have ssh key, go generate one
```shell
ssh-keygen -t ed25519 -C "my-backup-key"
```
* Copy public key to remote server
```shell
ssh-copy-id -i ~/.ssh/id_ed25519.pub user@hostname
```
* Copy `example.conf` to `<project>.conf`, fill it in and remove the `echo "Remove me"; exit 2` lines.
  Every setting is explained there.

## Usage
```shell
./create.sh project.conf                    # back up, prune, compact, check free space
./list.sh project.conf                      # list archives
./extract.sh project.conf <dest> <archive>  # restore an archive into <dest> (relative to the current directory)
./key-export.sh project.conf                # print the repository key; keep a copy somewhere safe
```
The config may be an absolute path, relative to the current directory, or relative to the scripts' directory.

## What a backup run does
1. Checks over ssh that the repository exists, and creates it (`borg init --encryption repokey`) if not.
   If the server cannot be reached, the run fails instead.
2. Runs `EXEC_BEFORE`; if it fails, the backup still runs but the run counts as failed.
3. `borg create` an archive named `<PROJECT_NAME>-YYYYmmdd-HHMMSS`.
4. Runs `EXEC_AFTER`, whether the backup succeeded or not.
5. `borg prune` the project's archives (`<PROJECT_NAME>-*`), so several projects can share a repository.
6. `borg compact` (borg 1.2 and later): since borg 1.2, prune alone frees no space.
7. When `MIN_FREE_GB` is set, checks the free space on the remote (needs `df` over ssh, so not with a key
   restricted to `borg serve`).

## Errors and alerts
* Every failed step is written to stderr with a timestamp; progress goes to stdout.
* The exit code follows borg: 0 ok, 1 warnings, 2 errors.
* On any warning or error (including configuration errors and interruption):
  * a Telegram message is sent (`TELEGRAM_BOT_TOKEN`, `TELEGRAM_CHAT_ID`) and/or a JSON POST to `WEBHOOK_URL`
    (Slack, Mattermost, Discord, n8n, ...) with the result, the failed steps, the archive, the free space and
    the duration;
  * `EXEC_ON_ERROR` runs, with `$BACKUP_STATUS`, `$BACKUP_ERRORS` and `$BACKUP_REPORT` (the whole result as
    text, the same as the Telegram message), e.g. to send an e-mail.
* On success (the run got to the end without errors or warnings):
  * `EXEC_ON_SUCCESS` runs, with `$BACKUP_STATUS` (0) and `$BACKUP_REPORT`, e.g. to e-mail every result;
  * Telegram and the webhook are sent too with `NOTIFY_ON=always`.

  A notification or hook that fails, or none being set for a failure, is reported on stderr. Heartbeat and
  notifications use curl, or GNU wget when curl is not installed; tokens and webhook URLs are passed to them
  on stdin, so they do not show in the process list.
* `HEARTBEAT_URL` is pinged only when a run made its backup and reached its end without errors (warnings are
  fine). A monitoring service (e.g. healthchecks.io) then
  alerts you when backups stop for any reason, including a broken cron, a dead server or a broken mail setup.

Run it from cron with stdout in a log and stderr left to cron, so that only problems are mailed:
```shell
MAILTO=admin@example.com
30 2 * * * /opt/backup/create.sh /opt/backup/project.conf >> /var/log/backup-project.log
```

## Tests
The tests run in Docker (Debian 12, borg 1.2) against a real borg repository, with a fake ssh and a small
tmpfs to simulate a full remote disk:
```shell
tests/run.sh                    # all functional tests
tests/run.sh functional test_disk_full test_prune_fails   # some of them
tests/run.sh lint               # ShellCheck
```

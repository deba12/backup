# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A few Bash wrappers around [BorgBackup](https://www.borgbackup.org/) that back up directories to a remote
Borg repository over SSH, driven by one shell config file per project. There is no build step, no test suite
and no lint config. The scripts carry `# shellcheck` directives, so check changes with ShellCheck, run in
Docker (the `test-php` image has no ShellCheck):

```shell
docker run --rm --name test-backup-shellcheck-$(date +%H%M) \
  --cpus=4 --cpuset-cpus=0-3 --memory=4g --memory-swap=4g \
  -v "$PWD:/mnt:ro" -w /mnt koalaman/shellcheck:stable -x *.sh
```

## Usage

Every script takes the project config as its first argument:

```shell
./create.sh project.conf                  # create archive, then prune
./list.sh project.conf                    # borg list
./extract.sh project.conf <dest> <archive>
./key-export.sh project.conf              # borg key export (repokey backup)
```

`example.conf` is the template. It ends with `echo "Remove me"; exit 2` on purpose, so an unedited copy
refuses to run; the copy must drop those lines. `README.md` documents each variable.

## How the scripts fit together

- **`include.sh` is sourced, never run.** Each entry script sets `dirname="$(dirname "$0")"` and then sources
  it; `include.sh` relies on that variable. It unsets all config variables (so nothing leaks in from the
  environment), sources the config, checks that `borg` is installed, validates the required variables and
  fills in defaults (`PROJECT_NAME` from the config file name, `BORG_RSH="ssh -i ~/.ssh/id_rsa"`, keep
  7 daily / 4 weekly / 6 monthly, `BORG_COMPRESSION=zstd`). New config variables need a line in its `unset`
  block, a default or check here, and an entry in `example.conf` and `README.md`.
- **Config lookup:** `./$1` relative to the current directory first, then `$dirname/$1` (the script's
  directory). `extract.sh` `cd`s into the script directory before sourcing, so for it both resolve there, and
  the extract destination `$2` is also relative to the script directory.
- **The config is plain shell, sourced with `.`**, and `EXEC_BEFORE`, `EXEC_AFTER`, `EXEC_ON_ERROR` are
  `eval`ed. Configs are trusted code.
- **`create.sh`** checks whether the repository exists by running `${BORG_RSH} ${CONNECTION_STRING} test -e
  ${REPO_PATH}/config` over SSH (deliberately not `borg check`, which is far too slow), and creates it with
  `mkdir -p` + `borg init --encryption repokey` if missing. `BORG_RSH` is therefore used both by Borg and
  directly as an SSH command, so it must be an ssh-style command line. `BORG_REPO` (usually
  `${CONNECTION_STRING}:${REPO_PATH}`) is what Borg itself uses, so commands use the `::archive` shorthand.
- **`borg create` and `borg prune` commands are built as strings and `eval`ed**; exclude patterns are
  wrapped in single quotes. Keep quoting in mind when touching this.
- **Archives are named `${PROJECT_NAME}-YYYYmmdd-HHMMSS`** and prune uses
  `--glob-archives '${PROJECT_NAME}-*'`, so several projects can share one repository without pruning each
  other. A keep-weekly or keep-monthly of `0` omits that option.
- **Hooks and exit status:** `EXEC_BEFORE` runs before `borg create`; `EXEC_AFTER` runs after a successful
  create, `EXEC_ON_ERROR` after a failed one (prune failures do not trigger it). Prune runs either way. The
  exit code is the larger of the create and prune codes, following Borg's convention (0 ok, 1 warning,
  2 error); config and argument errors also exit 2.

## Other files

- `vzborg.sh` (on the `vzborg` branch) is a standalone third-party Proxmox (vzdump + Borg) tool. Nothing else here uses
  it, and it reads its own config from `/etc/vzborg/`.

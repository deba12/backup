# Test image: Borg 1.2 (Debian 12), ShellCheck, and the tools the scripts call. Built and run by tests/run.sh.
FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends borgbackup shellcheck ca-certificates curl wget python3 \
    && rm -rf /var/lib/apt/lists/*
# borg records the user name in each archive, so the calling user needs an entry
ARG UID=1000
RUN useradd --uid "$UID" --no-create-home --home-dir /tmp/home tester
ENV HOME=/tmp/home LANG=C.UTF-8

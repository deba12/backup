#!/bin/bash

dirname="$(dirname "$0")";

. "$dirname/include.sh"

if [ ! "$2" ]; then
    die "Missing second argument extract path"
fi

if [ ! "$3" ]; then
    die "Missing third argument archive"
fi

# the destination is relative to the current directory
cd "$2" || die "Cannot change to the extract path $2"

borg extract ::"${3}"

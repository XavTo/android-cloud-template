#!/bin/sh
set -eu

# Railway mounts the volume as root. Only this fixed setup step needs it.
if [ -L /storage/phone ]; then
    echo 'The Android storage directory must not be a symlink.' >&2
    exit 1
fi
install -d -m 0700 -o 10001 -g 10001 /storage/phone
export ANDROID_STORAGE=/storage/phone
exec setpriv --reuid=10001 --regid=10001 --clear-groups --no-new-privs /usr/bin/python3 /app/server.py

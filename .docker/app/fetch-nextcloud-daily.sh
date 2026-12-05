#!/bin/sh
# Fetch exactly the archive resolved by the workflow, not a new checksum
# from the moving daily URL after resolution.
set -eu
url=${1:?Missing daily URL}
expected=${2:?Missing resolved SHA-512}
archive=${3:?Missing archive destination}

case "$expected" in
    *[!0-9a-f]*)
        echo "Invalid resolved SHA-512" >&2
        exit 1
        ;;
esac
if [ "${#expected}" -ne 128 ]; then
    echo "Invalid resolved SHA-512 length" >&2
    exit 1
fi

curl -fsSL "$url" -o "$archive"
printf '%s  %s\n' "$expected" "$archive" | sha512sum -c -

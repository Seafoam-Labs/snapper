#!/bin/sh
# Verify vendored protocol XML against canonical copies in the sibling Aqueous
# checkout and installed wayland-protocols. Missing canonical sources are
# reported and skipped so the check works in standalone checkouts.
set -eu
cd "$(dirname "$0")/.."
status=0

check() {
    vendored=$1
    canonical=$2
    if [ ! -f "$canonical" ]; then
        echo "skip: $canonical not present"
        return 0
    fi
    if ! cmp -s "$vendored" "$canonical"; then
        echo "MISMATCH: $vendored differs from $canonical"
        status=1
    fi
}

check bindings/protocols/aqueous-capture-color-v1.xml \
    ../Aqueous/compositor/protocol/aqueous-capture-color-v1.xml
check bindings/protocols/ext-image-copy-capture-v1.xml \
    /usr/share/wayland-protocols/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml
check bindings/protocols/ext-image-capture-source-v1.xml \
    /usr/share/wayland-protocols/staging/ext-image-capture-source/ext-image-capture-source-v1.xml
check bindings/protocols/ext-foreign-toplevel-list-v1.xml \
    /usr/share/wayland-protocols/staging/ext-foreign-toplevel-list/ext-foreign-toplevel-list-v1.xml

if [ "$status" -eq 0 ]; then
    echo "protocol XML matches canonical copies"
fi
exit "$status"

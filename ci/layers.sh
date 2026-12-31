#!/bin/sh
#
# PurchaseCore's layers are named in each file's banner rather than split into
# targets, so that an app imports one module instead of three. This is what stops
# that being a gentleman's agreement: a Domain file may not reach for the actor, the
# observation machinery or the store, and a Port may not reach for the store.
#
# Comment lines are skipped, so a file may still *talk* about what it must not use.
#
# Every Swift file under the directory, however deep: SwiftPM compiles subfolders, and a
# file moved into `PurchaseCore/Domain/` was once outside every check here, the one for
# naming a layer included. `LAYERS_SOURCES` points this at another directory, which is
# how `ci/layers-test.sh` proves each spelling is caught.

set -eu
cd "$(dirname "$0")/.."
sources=${LAYERS_SOURCES:-Sources/PurchaseCore}
status=0

[ -d "$sources" ] || { echo "layers: there is no $sources to check"; exit 1; }
list=$(mktemp)
trap 'rm -f "$list"' EXIT
find "$sources" -type f -name '*.swift' | sort > "$list"
[ -s "$list" ] || { echo "layers: VACUOUS — no Swift file under $sources, so nothing was checked"; exit 1; }

check() { # layer, forbidden pattern
    while IFS= read -r file; do
        grep -q "^//  Layer: $1\$" "$file" || continue
        if grep -v '^[[:space:]]*//' "$file" | grep -n -E "$2" >/dev/null; then
            echo "layers: $file is a $1 file and mentions: $(grep -v '^[[:space:]]*//' "$file" | grep -o -E "$2" | sort -u | tr '\n' ' ')"
            status=1
        fi
    done < "$list"
}

# `PurchaseStoreFront…` is a port's own business; `PurchaseStore` is not, wherever on the
# line it stands. `PurchaseStore[^F]` needed a character after it, and let the name through
# at the end of a line: `var owner: PurchaseStore`.
check Domain '@MainActor|import Observation|@Observable|PurchaseStore|PurchaseCommanding|PurchaseStateProviding'
check Port '@MainActor|import Observation|@Observable|PurchaseStore([^F]|$)'

while IFS= read -r file; do
    grep -q -E '^//  Layer: (Domain|Port|Application)$' "$file" || { echo "layers: $file names no layer"; status=1; }
done < "$list"

# Core imports Foundation and Observation, and nothing else from Apple. However the
# import is written: with any access level, behind an attribute (`@preconcurrency`,
# `@_implementationOnly`, `@_spi(…)`), or of one declaration (`import struct
# SwiftUI.Color`). Matching only `public ` and `internal ` let `private import SwiftUI`
# through with "layers: clean". A name is matched by its start, so `StoreKitTest` and
# `SwiftUICore` are caught too. And wherever on the line the statement starts: after a
# `;` as well as at the beginning — `import Foundation; import StoreKit` got through.
attribute='@[A-Za-z_]+(\([^)]*\))?[[:space:]]+'
access='(public|package|internal|fileprivate|private)[[:space:]]+'
kind='(typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+'
forbidden='(StoreKit|SwiftUI|AppKit|UIKit|Combine)'
while IFS= read -r file; do
    if grep -v '^[[:space:]]*//' "$file" | grep -n -E "(^|;)[[:space:]]*($attribute)*($access)?import[[:space:]]+($kind)?$forbidden" >/dev/null; then
        echo "layers: $file imports an Apple UI or store framework: $(grep -v '^[[:space:]]*//' "$file" | grep -E "(^|;)[[:space:]]*($attribute)*($access)?import[[:space:]]+($kind)?$forbidden" | tr '\n' ' ')"
        echo "layers: PurchaseCore must not import an Apple UI or store framework"
        status=1
    fi
done < "$list"

[ "$status" -eq 0 ] && echo "layers: clean"
exit "$status"

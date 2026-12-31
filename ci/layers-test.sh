#!/bin/sh
#
# What it does: proves `ci/layers.sh` CATCHES what it is there to catch. A check that
#   prints "clean" is only worth something if it would have said otherwise, and this one
#   has twice passed a spelling it had not thought of. Each case here is a small tree of
#   Swift files, handed to layers.sh through `LAYERS_SOURCES`: the clean ones must pass,
#   and each of the others must fail **and say why**.
#
# How to run it: `./ci/layers-test.sh`, or `make layers-test` (part of `make check`).
#
# What it needs: a POSIX shell, `grep`, `find`. No toolchain, no network.
#
# Where its results go: stdout, one line per case; exit 1 at the first case that went the
#   wrong way. Its fixtures are made in a temporary directory and removed.

set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cases=0

file() { # path under the case's tree, layer, then the file's lines
    path=$tree/$1
    mkdir -p "$(dirname "$path")"
    printf '//\n//  Layer: %s\n//\n' "$2" > "$path"
    shift 2
    for line in "$@"; do printf '%s\n' "$line" >> "$path"; done
}

begin() { # name of the case
    cases=$((cases + 1))
    name=$1
    tree=$work/case$cases
    mkdir -p "$tree"
}

passes() {
    if ! output=$(LAYERS_SOURCES=$tree ./ci/layers.sh 2>&1); then
        echo "layers-test: \"$name\" should be clean, and was refused:"
        echo "$output"
        exit 1
    fi
    echo "clean:  $name"
}

fails() { # what the output must say
    if output=$(LAYERS_SOURCES=$tree ./ci/layers.sh 2>&1); then
        echo "layers-test: \"$name\" PASSED. It must not:"
        echo "$output"
        exit 1
    fi
    if ! printf '%s\n' "$output" | grep -q -F -- "$1"; then
        echo "layers-test: \"$name\" failed, but not for the reason it should (\"$1\"):"
        echo "$output"
        exit 1
    fi
    echo "caught: $name"
}

# --- What must pass ---------------------------------------------------------------------

begin "one file of each layer, minding its own business"
file Thing.swift Domain 'public import Foundation' 'public struct Thing {}'
file Reading.swift Port 'public protocol Reading: Sendable {}'
file PurchaseStore.swift Application 'public import Observation' '@MainActor @Observable public final class PurchaseStore {}'
passes

begin "a port that names PurchaseStoreFront…, which is its own business"
file StoreFront.swift Port 'public typealias PurchaseStoreFronting = Sendable' 'let front: PurchaseStoreFronting? = nil'
passes

begin "a file that only TALKS about what it must not use, in comments"
file Thing.swift Domain '// Not on the @MainActor: PurchaseStore is.' '    /// import SwiftUI would be wrong here; import StoreKit too' 'struct Thing {}'
passes

begin "a name that merely contains a forbidden one further in"
file Thing.swift Domain 'import Foundation' 'let note = "see MySwiftUIKit"' 'import MyStoreKitShim'
passes

begin "files in subfolders, each naming its layer"
file Domain/Thing.swift Domain 'struct Thing {}'
file Ports/Deep/Reading.swift Port 'protocol Reading {}'
passes

# --- What must be caught ----------------------------------------------------------------

begin "a domain file on the main actor"
file Thing.swift Domain '@MainActor struct Thing {}'
fails 'is a Domain file and mentions: @MainActor'

begin "a domain file that names the store"
file Thing.swift Domain 'func tell(_ store: PurchaseStore) {}'
fails 'is a Domain file and mentions: PurchaseStore'

begin "a port that names the store in the middle of a line"
file Reading.swift Port 'func read(for store: PurchaseStore) -> Int { 0 }'
fails 'is a Port file and mentions: PurchaseStore'

begin "a port that names the store AT THE END OF A LINE"
file Reading.swift Port 'struct Reader {' '    var owner: PurchaseStore' '}'
fails 'is a Port file and mentions: PurchaseStore'

begin "a port whose function RETURNS the store, last thing on the line"
file Reading.swift Port 'protocol Making {' '    func make() -> PurchaseStore' '}'
fails 'is a Port file and mentions: PurchaseStore'

begin "a port that imports Observation"
file Reading.swift Port 'public import Observation' 'protocol Reading {}'
fails 'is a Port file and mentions: import Observation'

begin "a file that names no layer"
mkdir -p "$tree"
printf 'struct Stray {}\n' > "$tree/Stray.swift"
fails 'names no layer'

begin "a file IN A SUBFOLDER that names no layer"
file Thing.swift Domain 'struct Thing {}'
mkdir -p "$tree/Domain"
printf 'struct Stray {}\n' > "$tree/Domain/Stray.swift"
fails 'Domain/Stray.swift names no layer'

begin "a domain file IN A SUBFOLDER that names the store"
file Domain/Deep/Thing.swift Domain 'let store: PurchaseStore? = nil'
fails 'Domain/Deep/Thing.swift is a Domain file and mentions: PurchaseStore'

begin "a file IN A SUBFOLDER that imports StoreKit"
file Ports/Reading.swift Port 'import StoreKit'
fails 'must not import an Apple UI or store framework'

for spelling in \
    'import StoreKit' \
    'public import SwiftUI' \
    'private import SwiftUI' \
    'internal import UIKit' \
    'package import AppKit' \
    'fileprivate import Combine' \
    '@preconcurrency import StoreKit' \
    '@_implementationOnly import StoreKit' \
    '@_spi(Private) public import SwiftUI' \
    'import struct SwiftUI.Color' \
    'import StoreKitTest' \
    'import SwiftUICore' \
    '    import StoreKit' \
    'import Foundation; import StoreKit' \
    'import Foundation;import SwiftUI' \
    'let x = 1; @preconcurrency private import UIKit'
do
    begin "an import written as: $spelling"
    file Thing.swift Application "$spelling" 'struct Thing {}'
    fails 'must not import an Apple UI or store framework'
done

# --- What must not pass for having nothing to look at -----------------------------------

begin "a directory with no Swift in it"
printf 'nothing\n' > "$tree/README.md"
fails 'VACUOUS'

begin "a directory that is not there"
tree=$work/missing
fails 'there is no'

echo "layers-test: clean — $cases cases"

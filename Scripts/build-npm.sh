#!/bin/sh
# Builds the binary that the npm package ships: one file for Apple silicon and Intel Macs.
# `npm pack` and `npm publish` run this first.
set -eu

cd "$(dirname "$0")/.."

# The package and the tool must say the same version.
package_version=$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' package.json | head -1)
tool_version=$(sed -n 's/^let version = "\([^"]*\)"$/\1/p' Sources/zapr/main.swift)
if [ -z "$package_version" ] || [ "$package_version" != "$tool_version" ]; then
    echo "error: package.json has version '$package_version' and Sources/zapr/main.swift has '$tool_version'" >&2
    exit 1
fi

# This Mac's own architecture comes last, because each build points `.build/release` at itself.
case "$(uname -m)" in
    arm64) order="x86_64 arm64" ;;
    *) order="arm64 x86_64" ;;
esac
for arch in $order; do
    swift build -c release --arch "$arch"
done

lipo -create \
    .build/arm64-apple-macosx/release/zapr \
    .build/x86_64-apple-macosx/release/zapr \
    -output bin/zapr-darwin
# The debug symbols name every source file by its full path on the Mac that built it, and so
# the user name of whoever built it. They stay out of the package.
strip -S -x bin/zapr-darwin 2>/dev/null
codesign --force --sign - bin/zapr-darwin
if grep -a -q -e "$HOME" -e "$(id -un)" bin/zapr-darwin; then
    echo "error: bin/zapr-darwin still holds a path or the user name of this Mac" >&2
    exit 1
fi

built_version=$(bin/zapr-darwin --version)
if [ "$built_version" != "$package_version" ]; then
    echo "error: the built binary says version '$built_version'" >&2
    exit 1
fi
echo "Built bin/zapr-darwin $built_version ($(lipo -archs bin/zapr-darwin))"

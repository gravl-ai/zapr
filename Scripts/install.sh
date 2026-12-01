#!/bin/sh
# Builds zapr and copies the binary to a directory on your PATH.
#
#   ./Scripts/install.sh              installs to ~/.local/bin
#   ./Scripts/install.sh /usr/local/bin
set -eu

cd "$(dirname "$0")/.."
destination="${1:-$HOME/.local/bin}"

swift build -c release
mkdir -p "$destination"
cp .build/release/zapr "$destination/zapr"
echo "Installed $destination/zapr"

case ":$PATH:" in
    *":$destination:"*) ;;
    *) echo "Note: $destination is not on your PATH. Add it, or call zapr by its full path." ;;
esac

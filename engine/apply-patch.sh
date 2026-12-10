#!/bin/bash
# Wendet einen Moonvisor-Patch auf eine Quelle der UTM-Build-Kette an (aufgerufen aus build_dependencies.sh).
# Passt er nicht, landen die abgelehnten Stellen und die betroffenen Dateien im Protokoll, damit sich der Patch
# auf den neuen Stand bringen lässt, ohne die Quellen selbst zu holen.
#
# Aufruf: apply-patch.sh <quellordner> <patch>
set -uo pipefail
DIR="$1"
PATCH="$2"
if patch -d "$DIR" -p1 < "$PATCH"; then
    exit 0
fi
echo "✗ $(basename "$PATCH") passt nicht zu $(basename "$DIR")" >&2
find "$DIR" -name '*.rej' -print0 | while IFS= read -r -d '' rej; do
    echo "::group::Abgelehnt: ${rej#"$DIR"/}"
    cat "$rej"
    echo "::endgroup::"
    source_file="${rej%.rej}"
    echo "::group::Aktuell: ${source_file#"$DIR"/}"
    cat -n "$source_file"
    echo "::endgroup::"
done
exit 1

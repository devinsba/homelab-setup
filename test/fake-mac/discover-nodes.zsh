#!/bin/sh
# Prints $FAKE/discover.N.out on the Nth run (or $FAKE/discover.out).
echo "discover-nodes $*" >> "$FAKE/log"
n=$(( $(cat "$FAKE/discover.count" 2>/dev/null || echo 0) + 1 ))
echo $n > "$FAKE/discover.count"
f=$FAKE/discover.$n.out
[ -f "$f" ] || f=$FAKE/discover.out
cat "$f"

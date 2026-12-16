#!/bin/bash
# SPDX-FileCopyrightText: 2026 Yaroslav Halchenko <yaroslav.o.halchenko@dartmouth.edu>
# SPDX-License-Identifier: MIT
#
# Generated with Claude Code 2.1.347 / Claude Opus 5.5
#
# Create (or tear down) a Google Drive fixture folder for testing
# `rclone gitannex` importtree support.  See
# docs/designs/annex-importtree-gdrive/gitannex-importtree.md ("Live Google Drive scenario").
#
# Usage:
#   gdrive-importtree-fixture.sh create    # fails if the folder already exists
#   gdrive-importtree-fixture.sh list      # rclone lsjson of the fixture
#   gdrive-importtree-fixture.sh teardown  # rclone purge (goes to Drive trash)
#
# Env:
#   REMOTE  rclone remote with write access to "My Drive" (default: gdrive)
#   FOLDER  fixture folder name                            (default: rclone-gitannex-importtree-test)

set -eu -o pipefail

REMOTE=${REMOTE:-gdrive}
FOLDER=${FOLDER:-rclone-gitannex-importtree-test}
DST="$REMOTE:$FOLDER"

die() { echo "ERROR: $*" >&2; exit 1; }

folder_exists() {
    rclone lsf --dirs-only --max-depth 1 "$REMOTE:" | grep -qxF "$FOLDER/"
}

# Seeded pseudo-random bytes, so reruns upload identical binaries.
randbytes() {  # seed nbytes outfile
    python3 -I -c 'import random,sys; r=random.Random(sys.argv[1]); sys.stdout.buffer.write(r.randbytes(int(sys.argv[2])))' "$1" "$2" > "$3"
}

up() {  # local-file remote-relative-path [extra rclone args...]
    local src=$1 rel=$2; shift 2
    rclone copyto "$@" "$src" "$DST/$rel"
}

updup() {  # like up, but creates a same-named sibling if rel already exists
    local src=$1 rel=$2; shift 2
    local tmprel; tmprel="$(dirname "$rel")/.fixture-tmp-$(basename "$rel")"
    rclone copyto "$@" "$src" "$DST/$tmprel"
    rclone moveto --no-check-dest "$DST/$tmprel" "$DST/$rel"
}

create() {
    folder_exists && die "$DST already exists; run teardown first"
    tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
    cd "$tmp"

    # --- plain files: names, nesting, extension edge cases -----------------
    printf 'fixture for rclone gitannex importtree\n' > README.txt
    printf 'unicode and # in path\n' > u.txt
    : > empty.dat
    printf 'dotfile\n' > hidden
    printf 'no extension\n' > noext
    randbytes data 1048576 data.bin
    randbytes clip 8388608 clip.mp4
    mkdir -p tgz && cp README.txt tgz/ && touch -d @0 tgz/README.txt \
        && tar -C tgz --owner=0 --group=0 --numeric-owner -cf - README.txt | gzip -n > archive.tar.gz
    randbytes report 4096 report.bin
    randbytes longext 2048 longext.bin

    up README.txt         "README.txt"
    up u.txt              "sub dir/ünïcödé #1.txt"
    up data.bin           "sub dir/deeper/data.bin"
    up empty.dat          "empty.dat"
    up hidden             ".hidden"
    up noext              "noext"
    up clip.mp4           "media/clip.mp4"
    up archive.tar.gz     "archive.tar.gz"
    up report.bin         "v1.2 report.final.docx"   # binary upload, extension edge case
    up longext.bin        "data.backup.jsonld"       # extension longer than 4 chars

    # --- native Google files (converted on upload) -------------------------
    printf '# Notes\n\nSome *notes* for the fixture.\n' > notes.md
    pandoc -o notes.docx notes.md
    printf '# Talk\n\n## Slide 1\n\nHello\n' > talk.md
    pandoc -o talk.pptx talk.md
    printf 'item,cost\nlaptop,1000\nmonitor,300\n' > budget.csv
    up notes.docx  "notes.docx"  --drive-import-formats docx   # -> Google Doc "notes"
    up talk.pptx   "talk.pptx"   --drive-import-formats pptx   # -> Google Slides "talk"
    up budget.csv  "budget.csv"  --drive-import-formats csv --drive-allow-import-name-change  # -> Google Sheet "budget"

    # --- same-name collisions ---------------------------------------------
    # Drive allows same-named siblings, but rclone's drive Put updates an
    # existing object even with --no-check-dest.  A server-side rename with
    # --no-check-dest does not look at the destination, so: upload under a
    # temporary name, then rename onto the target name.
    # 1. uploaded .pptx next to a native Slides exporting to the same name
    up talk.pptx   "dups/talk.pptx"
    updup talk.pptx "dups/talk.pptx" --drive-import-formats pptx
    # 2. identical content twice under one name -> should collapse to one entry
    randbytes same 4096 same.bin
    up same.bin    "dups/same.bin"
    updup same.bin "dups/same.bin"
    # 3. different content under one name; the older one must keep the name
    randbytes diff1 4096 diff1.bin; randbytes diff2 4096 diff2.bin
    up diff1.bin   "dups/diff.bin"
    sleep 2
    updup diff2.bin "dups/diff.bin"
    # 4. multi-part extension collision -> suffix goes before .tar.gz
    randbytes tgz2 2048 other.tar.gz
    up archive.tar.gz "dups/archive.tar.gz"
    updup other.tar.gz "dups/archive.tar.gz"

    # --- the same Drive object reachable from several paths ----------------
    rclone backend shortcut "$REMOTE:" "$FOLDER/sub dir/deeper/data.bin" "$FOLDER/linked/data-shortcut.bin"
    rclone backend shortcut "$REMOTE:" "$FOLDER/sub dir" "$FOLDER/linked/sub dir shortcut"

    echo "Created $DST"
    list
}

list() {
    rclone lsjson -R --hash -M "$DST"
}

teardown() {
    folder_exists || die "$DST does not exist"
    # Exact folder name only; Drive moves it to trash (use_trash default).
    rclone purge "$DST"
    echo "Purged $DST (in Drive trash)"
}

case "${1:-}" in
    create) create ;;
    list) list ;;
    teardown) teardown ;;
    *) die "usage: $0 create|list|teardown" ;;
esac

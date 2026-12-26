#!/bin/sh
# Build phase of KnifeMac: the repo's history as Resources/changelog.txt, for Knife Terminal › Changelog
# (macOS/ChangelogWindow.swift, parsed by KnifeKit/Changelog.swift). One commit a line: hash, date, author,
# subject, tab-separated. Authors go through .mailmap. Outside a git checkout the file is empty, and the
# window says so; it never fails a build.
out="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/changelog.txt"
mkdir -p "$(dirname "$out")"
git -C "$SRCROOT" log --no-merges --date=short --format='%h%x09%ad%x09%aN%x09%s' > "$out" 2>/dev/null || : > "$out"

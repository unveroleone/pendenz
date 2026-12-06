#!/bin/sh
# Runs the tests of the note editor's markdown (apple/NoteTextTests) on the Mac, without the
# app or a simulator: they compile with the files they test and nothing else.
set -eu
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -swift-version 6 -default-isolation MainActor -O \
    apple/Pendenz/Model/NoteMarkdown.swift apple/Pendenz/Model/NoteEditing.swift apple/Pendenz/Model/Links.swift \
    apple/NoteTextTests/NoteTextTests.swift -o "$out/notetext-tests"
"$out/notetext-tests"

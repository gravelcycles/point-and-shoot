#!/usr/bin/env python3
"""Copies the screenshots a UI test run kept out of its .xcresult, named after the test.

    export-screenshots.py build/UITests.xcresult screenshots

Tests keep a screenshot with an XCTAttachment whose lifetime is .keepAlways (failures keep
theirs automatically). CI uploads the folder as the `screenshots` artifact, so visual
changes can be looked at without a Mac. Never fails the build: a missing tool or an
unexpected manifest just exports less.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

result, out = sys.argv[1], sys.argv[2]
with tempfile.TemporaryDirectory() as raw:
    try:
        subprocess.run(["xcrun", "xcresulttool", "export", "attachments",
                        "--path", result, "--output-path", raw], check=True)
    except (subprocess.CalledProcessError, FileNotFoundError) as e:
        print(f"no attachments exported: {e}")
        sys.exit(0)

    os.makedirs(out, exist_ok=True)
    images = (".png", ".jpg", ".jpeg", ".heic")
    copied = set()
    try:
        with open(os.path.join(raw, "manifest.json")) as f:
            manifest = json.load(f)
        for test in manifest:
            # "LandscapeTests/testViewerTurnsSidewaysKeepingThePhoto()" → "LandscapeTests.testViewer…"
            test_name = re.sub(r"[^A-Za-z0-9_.-]+", ".", test.get("testIdentifier", "test")).strip(".")
            for a in test.get("attachments", []):
                src = a.get("exportedFileName", "")
                if not src.lower().endswith(images):
                    continue
                label = a.get("suggestedHumanReadableName") or src
                # Drop the "_0_<UUID>" Xcode appends; keep a failure marker.
                label = re.sub(r"_\d+_[0-9A-Fa-f-]{36}", "", label)
                if a.get("isAssociatedWithFailure"):
                    label = "FAILED-" + label
                dest = f"{test_name}--{label}"
                n = 1
                while dest in copied:
                    n += 1
                    base, ext = os.path.splitext(f"{test_name}--{label}")
                    dest = f"{base}-{n}{ext}"
                shutil.copy(os.path.join(raw, src), os.path.join(out, dest))
                copied.add(dest)
    except (OSError, ValueError, AttributeError, TypeError) as e:
        print(f"manifest unreadable ({e}); copying images as exported")
        for name in os.listdir(raw):
            if name.lower().endswith(images) and name not in copied:
                shutil.copy(os.path.join(raw, name), os.path.join(out, name))
                copied.add(name)
    print(f"{len(copied)} screenshots in {out}")

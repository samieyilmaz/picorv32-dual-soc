#!/usr/bin/env python3
"""Writes build/mkdocs-offline.yml: mkdocs.yml changed so the built site opens from
the file system (a phone, a USB stick) instead of needing a web server.

  - links end in .html, not in directories (a directory has no index when browsed as files)
  - the search index is embedded in the pages (Material's offline plugin)
  - no web font is fetched

Everything else, nav, languages, extensions, comes from mkdocs.yml unchanged.
"""

import os
import re

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
src = open(os.path.join(ROOT, "mkdocs.yml"), encoding="utf-8").read()


def swap(pattern, repl, text, flags=0):
    new, n = re.subn(pattern, repl, text, count=1, flags=flags)
    assert n == 1, f"mkdocs.yml no longer matches: {pattern}"
    return new


root = os.path.abspath(ROOT)
out = src
out = swap(r"^docs_dir: docs$", f"docs_dir: {root}/docs", out, re.M)
out = swap(r"^site_dir: build/site$", f"site_dir: {root}/build/site-offline", out, re.M)
out = swap(r"^use_directory_urls: true$", "use_directory_urls: false", out, re.M)
out = swap(r"  font:\n    text: Roboto\n    code: Roboto Mono\n", "  font: false\n", out)
out = swap(r"^plugins:\n  - search\n", "plugins:\n  - search\n  - offline\n", out, re.M)

out = swap(r"^  - tools/docs/inline_svg\.py$", f"  - {root}/tools/docs/inline_svg.py", out, re.M)

dest = os.path.join(root, "build", "mkdocs-offline.yml")
os.makedirs(os.path.dirname(dest), exist_ok=True)
open(dest, "w", encoding="utf-8").write(out)
print("wrote", os.path.relpath(dest, root))

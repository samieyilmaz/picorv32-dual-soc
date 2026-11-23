#!/usr/bin/env python3
"""Finishes the offline site (build/site-offline/) and zips it into build/picorv-docs.zip.

Material's offline search loads a small shim (squidfunk/iframe-worker, MIT) from a
CDN so that search works over file://. Here it is vendored next to this script and
the pages point at the copy inside the site, so nothing is fetched when the pages
are opened without a connection.
"""

import os
import shutil
import zipfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SITE = os.path.join(ROOT, "build", "site-offline")
SHIM_SRC = os.path.join(os.path.dirname(__file__), "iframe-worker-shim.js")
SHIM_REL = "assets/javascripts/iframe-worker-shim.js"
CDN = 'src="https://unpkg.com/iframe-worker/shim"'

shutil.copy(SHIM_SRC, os.path.join(SITE, SHIM_REL))

patched = 0
for dirpath, _, files in os.walk(SITE):
    for name in files:
        if not name.endswith(".html"):
            continue
        path = os.path.join(dirpath, name)
        text = open(path, encoding="utf-8").read()
        if CDN not in text:
            continue
        rel = os.path.relpath(os.path.join(SITE, SHIM_REL), dirpath).replace(os.sep, "/")
        open(path, "w", encoding="utf-8").write(text.replace(CDN, f'src="{rel}"'))
        patched += 1

zip_path = os.path.join(ROOT, "build", "picorv-docs.zip")
with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as z:
    for dirpath, _, files in os.walk(SITE):
        for name in files:
            full = os.path.join(dirpath, name)
            z.write(full, os.path.join("picorv-docs", os.path.relpath(full, SITE)))

print(f"patched {patched} pages; wrote {os.path.relpath(zip_path, ROOT)} "
      f"({os.path.getsize(zip_path) // 1024} KB)")

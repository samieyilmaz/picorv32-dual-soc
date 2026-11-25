#!/usr/bin/env python3
"""Builds build/picorv-docs.apk: the offline documentation site inside a tiny WebView app.

Needs the offline site (`make docs-offline` runs first) and an Android SDK with
platforms;android-34 and build-tools;34.0.0 (ANDROID_SDK_ROOT, default ~/android-sdk).
No Gradle: aapt2 + javac + d8 + zipalign + apksigner, so there is nothing to download
besides those two SDK packages. The APK is signed with a throw-away debug key kept in
build/apk/, which is enough to sideload it.
"""

import glob
import os
import shutil
import subprocess
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", "..", ".."))
BUILD = os.path.join(ROOT, "build")
WORK = os.path.join(BUILD, "apk")
SITE = os.path.join(BUILD, "site-offline")
OUT = os.path.join(BUILD, "picorv-docs.apk")

SDK = os.environ.get("ANDROID_SDK_ROOT") or os.path.expanduser("~/android-sdk")
API, BT = "34", "34.0.0"
BT_DIR = os.path.join(SDK, "build-tools", BT)
ANDROID_JAR = os.path.join(SDK, "platforms", f"android-{API}", "android.jar")


def run(*cmd):
    print("+", " ".join(os.path.relpath(c, ROOT) if os.path.isabs(c) else c for c in cmd))
    subprocess.run(cmd, check=True)


def main():
    for need in (os.path.join(SITE, "index.html"), ANDROID_JAR, os.path.join(BT_DIR, "aapt2")):
        if not os.path.exists(need):
            sys.exit(f"missing {need}\n(run `make docs-offline`; install platforms;android-{API} and build-tools;{BT})")

    shutil.rmtree(WORK, ignore_errors=True)
    for d in ("classes", "dex", "assets"):
        os.makedirs(os.path.join(WORK, d))
    shutil.copytree(SITE, os.path.join(WORK, "assets", "picorv-docs"))

    # resources (the icon) -> compiled, then the manifest + resources + assets -> a base APK
    res_zip = os.path.join(WORK, "res.zip")
    run(os.path.join(BT_DIR, "aapt2"), "compile", "--dir", os.path.join(HERE, "res"), "-o", res_zip)
    base = os.path.join(WORK, "base.apk")
    run(os.path.join(BT_DIR, "aapt2"), "link", "-o", base, "-I", ANDROID_JAR,
        "--manifest", os.path.join(HERE, "AndroidManifest.xml"),
        "--min-sdk-version", "24", "--target-sdk-version", API,
        "--version-code", "1", "--version-name", "1.0",
        "-A", os.path.join(WORK, "assets"), res_zip)

    # the code: javac -> d8 -> classes.dex, added to the APK
    sources = glob.glob(os.path.join(HERE, "src", "**", "*.java"), recursive=True)
    run("javac", "--release", "8", "-classpath", ANDROID_JAR, "-d", os.path.join(WORK, "classes"), *sources)
    classes = glob.glob(os.path.join(WORK, "classes", "**", "*.class"), recursive=True)
    run(os.path.join(BT_DIR, "d8"), "--lib", ANDROID_JAR, "--min-api", "24",
        "--output", os.path.join(WORK, "dex"), *classes)
    with zipfile.ZipFile(base, "a", zipfile.ZIP_DEFLATED) as z:
        z.write(os.path.join(WORK, "dex", "classes.dex"), "classes.dex")

    # align, sign
    aligned = os.path.join(WORK, "aligned.apk")
    run(os.path.join(BT_DIR, "zipalign"), "-f", "-p", "4", base, aligned)
    keystore = os.path.join(BUILD, "apk-debug.keystore")
    if not os.path.exists(keystore):
        run("keytool", "-genkeypair", "-keystore", keystore, "-storepass", "android", "-keypass", "android",
            "-alias", "debug", "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000",
            "-dname", "CN=PicoRV32 Docs (debug)")
    run(os.path.join(BT_DIR, "apksigner"), "sign", "--ks", keystore, "--ks-pass", "pass:android",
        "--key-pass", "pass:android", "--out", OUT, aligned)
    run(os.path.join(BT_DIR, "apksigner"), "verify", OUT)
    print(f"wrote {os.path.relpath(OUT, ROOT)} ({os.path.getsize(OUT) // 1024} KB)")


if __name__ == "__main__":
    main()

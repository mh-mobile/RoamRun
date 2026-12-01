#!/usr/bin/env python3
"""Checks that `roamrun mcp`, started through a link to the app's binary as the `roamrun` command is, says the
app's version — and goes on saying it when the app is updated while it runs. CI runs it; no device is asked anything.

    python3 scripts/mcp-version-check.py RoamRun.app
"""
import json, os, plistlib, shutil, subprocess, sys, tempfile, threading

with tempfile.TemporaryDirectory() as folder:
    app = os.path.join(folder, "RoamRun.app")
    shutil.copytree(sys.argv[1], app, symlinks=True)
    plist, link = os.path.join(app, "Contents/Info.plist"), os.path.join(folder, "roamrun")
    os.symlink(os.path.join(app, "Contents/MacOS/RoamRun"), link)
    with open(plist, "rb") as file: info = plistlib.load(file)
    version = info["CFBundleShortVersionString"]

    def said(update):
        server = subprocess.Popen([link, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        timer = threading.Timer(30, server.kill)
        timer.start()
        def ask(method, params):
            server.stdin.write(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}) + "\n")
            server.stdin.flush()
            return json.loads(server.stdout.readline())["result"]
        try:
            ask("ping", {})
            if update:
                with open(plist + ".new", "wb") as file: plistlib.dump({**info, "CFBundleShortVersionString": "99.0.0"}, file)
                os.replace(plist + ".new", plist)
            return ask("initialize", {"protocolVersion": "2025-06-18"})["serverInfo"]["version"]
        finally:
            timer.cancel()
            server.kill()
            server.wait()

    for case, update in (("through a link", False), ("updated while it runs", True)):
        answer = said(update)
        print(f"{case}: {answer}")
        if answer != version: sys.exit(f"roamrun mcp, {case}, says {answer}, not {version}")

#!/usr/bin/env python3
#
# Helper for tests/cram/e2e: force a build of the "smoke" builder through the
# REST API, wait for it to finish and print one line per step. On failure the
# logs of the failed steps are printed too. Exits 0 only if the build
# succeeded.
#
# Usage: run-build.py [base_url] [timeout_seconds]

import json
import sys
import time
import urllib.request

base = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8010"
timeout = int(sys.argv[2]) if len(sys.argv) > 2 else 300
api = base.rstrip("/") + "/api/v2"

RESULTS = ["success", "warnings", "failure", "skipped", "exception", "retry"]


def get(path):
    with urllib.request.urlopen(api + path, timeout=30) as r:
        return json.load(r)


def post(path, data):
    req = urllib.request.Request(
        api + path,
        data=json.dumps(data).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def wait_for(what, check):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            value = check()
            if value:
                return value
        except (OSError, ValueError):
            pass  # master not up yet
        time.sleep(2)
    sys.exit("timeout waiting for " + what)


def worker_connected():
    workers = get("/workers?name=smoke-worker")["workers"]
    return workers and workers[0]["connected_to"]


wait_for("worker to connect", worker_connected)

builderid = get("/builders?name=smoke")["builders"][0]["builderid"]
res = post(
    "/forceschedulers/force",
    {"id": 1, "jsonrpc": "2.0", "method": "force", "params": {"builderid": builderid}},
)
if "error" in res:
    sys.exit("force failed: " + json.dumps(res["error"]))
# result is [buildsetid, {builderid: buildrequestid}]
brid = res["result"][1][str(builderid)]


def build_done():
    builds = get("/buildrequests/%d/builds" % brid)["builds"]
    if builds and builds[0]["complete"]:
        return builds[0]
    return None


build = wait_for("build to finish", build_done)

steps = get("/builds/%d/steps" % build["buildid"])["steps"]
for step in steps:
    print("%s: %s" % (step["name"], RESULTS[step["results"]]))

if build["results"] != 0:
    for step in steps:
        if step["results"] not in (0, 3):
            for log in get("/steps/%d/logs" % step["stepid"])["logs"]:
                url = "%s/logs/%d/raw" % (api, log["logid"])
                with urllib.request.urlopen(url, timeout=30) as r:
                    print("--- %s/%s" % (step["name"], log["slug"]))
                    print(r.read().decode(errors="replace")[-3000:])
    sys.exit(1)

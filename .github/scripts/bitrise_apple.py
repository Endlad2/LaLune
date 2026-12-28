#!/usr/bin/env python3
"""Fetch Apple artifacts from Bitrise for the GitHub build workflow.

The GitHub jobs remain the orchestration layer (so release assets and job
dependencies stay where they were); the actual macOS compilation runs on
Bitrise.  Bitrise webhooks are intentionally not used: every workflow run
starts at most one Bitrise build for the selected commit and reuses an active
or already successful one, which makes workflow_dispatch deterministic.
"""

import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

API_BASE = "https://api.bitrise.io/v0.1"
APP = os.environ["BITRISE_APP_SLUG"]
TOKEN = os.environ["BITRISE_TOKEN"]
MODE = sys.argv[1]
WORKFLOW = "ios" if MODE == "ios" else "macos"
TARGET_KIND = os.environ.get("TARGET_KIND", "branch")  # tag | branch
TARGET_NAME = os.environ["TARGET_NAME"]
TARGET_BRANCH = os.environ.get("TARGET_BRANCH") or TARGET_NAME
COMMIT = os.environ["TARGET_COMMIT"]
TIMEOUT = int(os.environ.get("BITRISE_TIMEOUT_SECONDS", str(85 * 60)))
POLL = int(os.environ.get("BITRISE_POLL_SECONDS", "20"))


def api(path, method="GET", body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(
        API_BASE + path,
        data=data,
        method=method,
        headers={
            "Authorization": "token " + TOKEN,
            "Accept": "application/json",
            **({"Content-Type": "application/json"} if data is not None else {}),
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        detail = error.read(2000).decode("utf-8", "replace")
        raise SystemExit(f"Bitrise API {method} {path} failed: HTTP {error.code}: {detail}") from error


def target_builds():
    query = {"limit": 50}
    if TARGET_KIND == "tag":
        query["tag"] = TARGET_NAME
    data = api(f"/apps/{APP}/builds?{urllib.parse.urlencode(query)}").get("data", [])
    result = []
    for build in data:
        if build.get("triggered_workflow") != WORKFLOW:
            continue
        if build.get("commit_hash") and build["commit_hash"] != COMMIT:
            continue
        if TARGET_KIND == "tag" and build.get("tag") != TARGET_NAME:
            continue
        if TARGET_KIND != "tag" and build.get("branch") not in (None, TARGET_BRANCH):
            continue
        result.append(build)
    return result


def build_status(slug):
    return api(f"/apps/{APP}/builds/{slug}").get("data", {})


def start_build():
    params = {"workflow_id": WORKFLOW}
    if TARGET_KIND == "tag":
        params["tag"] = TARGET_NAME
    else:
        params["branch"] = TARGET_BRANCH
        params["commit_hash"] = COMMIT
    response = api(
        f"/apps/{APP}/builds",
        method="POST",
        body={
            "build_params": params,
            "hook_info": {"type": "bitrise"},
        },
    )
    data = response.get("data") or response
    results = data.get("results") or []
    slug = data.get("build_slug") or (
        results[0].get("build_slug") if results else None
    )
    if not slug:
        raise SystemExit(f"Bitrise started {WORKFLOW} but returned no build slug: {response}")
    print(f"Started Bitrise {WORKFLOW} build {slug} for {TARGET_NAME} ({COMMIT})", flush=True)
    return slug


def wait_for_build():
    existing = target_builds()
    successful = [b for b in existing if b.get("status") == 1]
    if successful:
        build = max(successful, key=lambda b: b.get("triggered_at", ""))
        print(f"Using successful Bitrise {WORKFLOW} build {build['slug']}", flush=True)
        return build["slug"]
    active = [b for b in existing if b.get("status") == 0]
    if active:
        build = max(active, key=lambda b: b.get("triggered_at", ""))
        slug = build["slug"]
        print(f"Waiting for active Bitrise {WORKFLOW} build {slug}", flush=True)
    else:
        slug = start_build()
    deadline = time.time() + TIMEOUT
    while time.time() < deadline:
        build = build_status(slug)
        status = build.get("status")
        if status == 1:
            print(f"Bitrise {WORKFLOW} build {slug} succeeded", flush=True)
            return slug
        if status in (2, 3):
            raise SystemExit(f"Bitrise {WORKFLOW} build {slug} finished with status {status}")
        print(f"Waiting for Bitrise {WORKFLOW} build {slug} (status {status})...", flush=True)
        time.sleep(POLL)
    raise SystemExit(f"Timed out waiting for Bitrise {WORKFLOW} build {slug}")


def artifacts(slug):
    return api(f"/apps/{APP}/builds/{slug}/artifacts").get("data", [])


def download_artifact(artifact, destination, build_slug):
    info = api(f"/apps/{APP}/builds/{build_slug}/artifacts/{artifact['slug']}").get("data", {})
    url = info.get("expiring_download_url")
    if not url:
        raise SystemExit(f"No download URL for Bitrise artifact {artifact.get('title')}")
    destination = pathlib.Path(destination)
    destination.parent.mkdir(parents=True, exist_ok=True)
    urllib.request.urlretrieve(url, destination)
    print(f"Downloaded {artifact.get('title')} -> {destination}", flush=True)


def fetch(slug, wanted, destination, required=True):
    available = {item.get("title"): item for item in artifacts(slug)}
    missing = []
    for title, local_name in wanted.items():
        artifact = available.get(title)
        if artifact is None:
            if required:
                missing.append(title)
            continue
        download_artifact(artifact, pathlib.Path(destination) / local_name, slug)
    if missing:
        raise SystemExit(
            f"Bitrise {WORKFLOW} build {slug} is missing artifacts: {sorted(missing)}; "
            f"available: {sorted(available)}"
        )


def main():
    slug = wait_for_build()
    if MODE == "ios":
        destination = pathlib.Path("ios-artifact")
        fetch(slug, {"LaLune-iOS-unsigned.zip": "LaLune-iOS-unsigned.zip"}, destination)
        with zipfile.ZipFile(destination / "LaLune-iOS-unsigned.zip") as archive:
            archive.extractall(destination)
        ipa = destination / "LaLune.ipa"
        if not ipa.is_file():
            ipa = next(destination.rglob("LaLune.ipa"), None)
        if ipa is None:
            raise SystemExit("Bitrise iOS artifact does not contain LaLune.ipa")
        ipa.replace(destination / "LaLune.ipa")
    elif MODE == "jorey":
        wanted = {}
        for family in ("jorey", "soar"):
            for arch in ("aarch64", "x86_64"):
                name = f"lalune-{family}-macos-{arch}"
                wanted[name] = name
        fetch(slug, wanted, pathlib.Path("apple-artifacts"))
    elif MODE == "macos":
        wanted = {
            "LaLune-macOS.zip": "LaLune-macOS.zip",
            "LaLune-macOS.dmg": "LaLune-macOS.dmg",
            "MacOS-core.zip": "MacOS-core.zip",
            "tots-client-aarch64-apple-darwin.tar.gz": "tots-client-aarch64-apple-darwin.tar.gz",
            "lalune-backend-macos": "lalune-backend-macos",
        }
        fetch(slug, wanted, pathlib.Path("Output"))
    else:
        raise SystemExit(f"Unknown mode: {MODE}")


if __name__ == "__main__":
    main()

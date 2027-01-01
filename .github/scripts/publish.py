"""Publish only complete, verified sets of archives. Run in the publish job."""

import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tarfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile


ARCHIVES = (
    "wstudio-linux-x86_64.tar.gz",
    "wstudio-macos-arm64.tar.gz",
    "wstudio-macos-x86_64.tar.gz",
    "wstudio-windows-arm64.zip",
    "wstudio-windows-x86_64.zip",
)


def digest(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def prepare(dist, build):
    """Check all five embedded identities before touching any GitHub release."""
    hashes = {}
    for name in ARCHIVES:
        path = dist / name
        member = name.split(".")[0] + "/BUILD.txt"
        if path.suffix == ".zip":
            with zipfile.ZipFile(path) as archive:
                embedded = archive.read(member)
        else:
            with tarfile.open(path) as archive:
                embedded = archive.extractfile(member).read()
        if embedded != build:
            raise ValueError(f"{name} belongs to a different build")
        hashes[name] = digest(path)
    sums = dist / "SHA256SUMS"
    sums.write_text("".join(f"{h}  {name}\n" for name, h in hashes.items()))
    hashes[sums.name] = digest(sums)
    return hashes


def api(path, method="GET", *, missing_ok=False, upload=None, **fields):
    headers = {"Authorization": "Bearer " + os.environ["GH_TOKEN"],
               "Accept": "application/vnd.github+json"}
    if upload is not None:
        url = path.split("{")[0] + "?" + urllib.parse.urlencode({"name": upload.name})
        headers["Content-Type"] = "application/octet-stream"
        headers["Content-Length"] = str(upload.stat().st_size)
        data = upload.open("rb")
    else:
        url = f'https://api.github.com/repos/{os.environ["GITHUB_REPOSITORY"]}/{path}'
        headers["Content-Type"] = "application/json"
        data = json.dumps(fields).encode() if fields else None
    try:
        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=300) as response:
            if response.status != 204:
                return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404 and missing_ok:
            return None
        print(error.read().decode(), file=sys.stderr)
        raise
    finally:
        if upload is not None:
            data.close()


def release(tag):
    return api("releases/tags/" + urllib.parse.quote(tag, safe=""), missing_ok=True)


def publish(dist, tag, sha, version, title):
    hashes = prepare(dist, f"{title}\ncommit {sha}\n".encode())
    rolling = tag == "rolling"
    old = release(tag)
    if not rolling and old:
        raise ValueError(f"Refusing to overwrite an existing release for {tag}")
    ref = api("git/ref/tags/rolling", missing_ok=True) if rolling else None
    if rolling and not old and ref:
        raise ValueError("A rolling tag exists without its release. Check the previous run.")
    archive = None
    if old:
        # GitHub can report a moving branch as target_commitish. Check the
        # actual tag against the build recorded when uploading these files.
        before = ref["object"]["sha"] if ref else None
        body = old["body"] or ""
        if old.get("immutable") or not before or f"Built from {before}." not in body.splitlines():
            raise ValueError("Check the existing rolling tag and release settings")
        if before == sha or api(f"compare/{before}...{sha}")["status"] != "ahead":
            print("Skipping a rerun or a commit that does not advance rolling.")
            return
        match = re.search(r"^Project format (\d+)\.\r?$", body, re.M)
        if not match:
            raise ValueError("The previous release is missing its project format")
        previous = int(match[1])
        if version < previous:
            raise ValueError("Refusing to roll the project format backwards")
        if version > previous:
            archive = f"format-{previous}"
            if release(archive):
                raise ValueError(f"Refusing to overwrite {archive}")
            if set(hashes) != {a["name"] for a in old["assets"] if a["state"] == "uploaded"}:
                raise ValueError("The previous release is incomplete")

    # Each draft has its own assets. Never clobber files on the live release.
    body = (f"Built from {sha}.\nProject format {version}.\n\n"
            "Download the archive for your platform and check SHA256SUMS. "
            "Keep a copy of your projects before updating. See FORMAT.md for conversion steps.")
    draft = api("releases", "POST", tag_name=f"candidate-{os.environ['GITHUB_RUN_ID']}-"
                f"{os.environ['GITHUB_RUN_ATTEMPT']}", target_commitish=sha,
                draft=True, prerelease=True, name=title, body=body)
    staged = f"releases/{draft['id']}"
    try:
        for name, checksum in hashes.items():
            path = dist / name
            asset = api(draft["upload_url"], "POST", upload=path)
            if (asset["name"], asset["size"], asset["state"], asset["digest"]) != (
                    name, path.stat().st_size, "uploaded", "sha256:" + checksum):
                raise ValueError(f"Invalid upload for {name}")
        assets = api(staged)["assets"]
        if len(assets) != len(hashes) or {a["name"] for a in assets} != set(hashes):
            raise ValueError("The staged release has unexpected or missing assets")
    except Exception:
        api(staged, "DELETE")
        raise

    created_archive = False
    if old:
        retired = f"releases/{old['id']}"
    try:
        if archive:
            ref = api(f"git/ref/tags/{archive}", missing_ok=True)
            if ref and ref["object"]["sha"] != before:
                raise ValueError(f"{archive} points to a different commit")
            if not ref:
                api("git/refs", "POST", ref=f"refs/tags/{archive}", sha=before)
                created_archive = True
            # Retag in place. The archive keeps its original assets and checksums.
            api(retired, "PATCH", tag_name=archive, name=f"wstudio {archive}",
                body=old["body"] + "\n\nUse this build to run `wstudio convert song.wsj song.json` "
                "and the current build to run `wstudio convert song.json new.wsj`.")
        elif old:
            api(retired, "PATCH", draft=True, tag_name=f"retired-{old['id']}")
        if rolling:
            if old:
                api("git/refs/tags/rolling", "PATCH", sha=sha, force=True)
            else:
                api("git/refs", "POST", ref="refs/tags/rolling", sha=sha)
        api(staged, "PATCH", tag_name=tag, draft=False, prerelease=True, make_latest="false")
    except Exception:
        # A dropped response can mean promotion actually succeeded.
        if api(staged)["draft"]:
            if rolling:
                ref = api("git/ref/tags/rolling", missing_ok=True)
                if ref and ref["object"]["sha"] == sha:
                    if old:
                        api("git/refs/tags/rolling", "PATCH", sha=before, force=True)
                    else:
                        api("git/refs/tags/rolling", "DELETE")
            if old and api(retired)["tag_name"] != tag:
                api(retired, "PATCH", tag_name=tag, draft=False,
                    name=old["name"], body=old["body"])
            # A failed bump may be reverted before the next release. Leave
            # the tag free for whichever commit actually retires that format.
            if created_archive:
                ref = api(f"git/ref/tags/{archive}", missing_ok=True)
                if ref and ref["object"]["sha"] == before:
                    api(f"git/refs/tags/{archive}", "DELETE")
            api(staged, "DELETE")
            raise
    if old and not archive:
        api(retired, "DELETE")


if __name__ == "__main__":
    tag, sha, version, title = sys.argv[1:]
    publish(Path("dist"), tag, sha, int(version), title)

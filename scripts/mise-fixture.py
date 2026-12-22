"""Install the packaged release through Mise's GitHub backend before publication."""

import filecmp
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


mise, repo, tag = sys.argv[1:]
mise = Path(mise).resolve()
version = tag[1:]
dist = Path(__file__).resolve().parents[1] / "dist"
release = dist / "release"
binary = "computer-decisions-darwin-arm64"
assets = (binary, "computer-decisions-skill.tar.gz", "LICENSE", "THIRD-PARTY-NOTICES.txt", "SHA256SUMS.txt")
releases = f"/api/v3/repos/{repo}/releases"


class GitHub(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.partition("?")[0]
        if path == releases or path in (f"{releases}/tags/{tag}", f"{releases}/latest"):
            body = json.dumps([metadata] if path == releases else metadata).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif path in downloads:
            with downloads[path].open("rb") as source:
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(os.fstat(source.fileno()).st_size))
                self.end_headers()
                shutil.copyfileobj(source, self.wfile)
        else:
            # In particular, the unprefixed version is not a release tag.
            self.send_error(404)


def check_install(home, port=None):
    home.mkdir()
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": str(home),
        "TMPDIR": str(home),
        "MISE_NO_CONFIG": "1",
        "MISE_DATA_DIR": str(home / "data"),
        "MISE_SYSTEM_DATA_DIR": str(home / "system"),
        "MISE_SYSTEM_CONFIG_DIR": str(home / "etc"),
        "MISE_SYSTEM_PLUGINS_DIRS": "",
        "MISE_USE_VERSIONS_HOST": "0",
        "MISE_GITHUB_GH_CLI_TOKENS": "0",
        "MISE_AUTO_INSTALL": "0",
        "MISE_OFFLINE": "1",
    }
    # Mise offline mode blocks loopback too. Permit only the fixture's port
    # during the install, then run both version checks fully offline.
    offline = '(version 1)(allow default)(deny network*)(allow network* (local unix))'

    def run(*args, profile=offline, offline_mode="1"):
        return subprocess.check_output(
            ["/usr/bin/sandbox-exec", "-p", profile, mise, *args],
            cwd=home, env={**env, "MISE_OFFLINE": offline_mode},
            stdin=subprocess.DEVNULL, text=True, timeout=60,
        ).strip()

    if port is not None:
        tool = f"github:{repo}[asset_pattern={binary},bin=computer-decisions,api_url={origin}/api/v3]@{version}"
        run("install", tool, profile=offline + f'(allow network-outbound (remote ip "localhost:{port}"))',
            offline_mode="0")
        installed = Path(run("exec", tool, "--", "/bin/sh", "-c", "command -v computer-decisions")).resolve()
        if home / "data" / "installs" not in installed.parents or not filecmp.cmp(
            installed, release / binary, shallow=False
        ):
            sys.exit("Mise did not install the packaged binary in its clean install directory.")
    else:
        tool = f"github:{repo}@{version}"
        run("link", tool, dist / "mise")

    event = json.loads(run("exec", tool, "--", "computer-decisions", "--version", "--json"))
    if event.get("type") != "version" or event.get("version") != version:
        sys.exit(f"Expected computer-decisions {version} from {tool}, got {event!r}.")


with tempfile.TemporaryDirectory(prefix="computer-decisions-mise-", dir="/tmp") as tmp:
    root = Path(tmp).resolve()
    with HTTPServer(("127.0.0.1", 0), GitHub) as server:
        origin = f"http://127.0.0.1:{server.server_port}"
        metadata = {"tag_name": tag, "draft": False, "prerelease": False,
                    "created_at": "2025-01-01T00:00:00Z", "assets": []}
        downloads = {}
        checksums = (release / "SHA256SUMS.txt").read_text().splitlines()
        digests = {name: f"sha256:{digest}" for digest, name in map(str.split, checksums)}
        for index, name in enumerate(assets, 1):
            asset = release / name
            if asset.is_symlink() or not asset.is_file():
                sys.exit(f"Expected regular release asset: {asset}")
            api = f"{releases}/assets/{index}"
            browser = f"/{repo}/releases/download/{tag}/{name}"
            downloads[api] = downloads[browser] = asset
            metadata["assets"].append({"name": name, "url": origin + api,
                                       "browser_download_url": origin + browser,
                                       "digest": digests.get(name)})
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check_install(root / "github", server.server_port)
        finally:
            server.shutdown()
    check_install(root / "linked")

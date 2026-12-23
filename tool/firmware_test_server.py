#!/usr/bin/env python3
"""Serves firmware packages to a debug build of the app as if they were releases.

Usage: firmware_test_server.py <directory with .ocfw files> [port]

Imitates the part of GitHub's release list the app reads. See
docs/firmware-update.md, "Testing with your own firmware".
"""

import json
import re
import sys
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

# The name `cargo xtask package` gives: platform slugs have one or two words, the rest up
# to the version is the hardware profile.
PACKAGE = re.compile(r"open-car-(egmp|virtual-car)-(.+)-v(\d+\.\d+\.\d+.*)\.ocfw")


def releases(directory: Path, base_url: str) -> list[dict]:
    result = []
    for path in sorted(directory.glob("*.ocfw")):
        match = PACKAGE.fullmatch(path.name)
        if match is None:
            print(f"Ignoring {path.name}", file=sys.stderr)
            continue
        platform, _, version = match.groups()
        result.append(
            {
                "tag_name": f"car-{platform}-v{version}",
                "draft": False,
                "prerelease": False,
                "body": "## What's New\n- A test build",
                "assets": [
                    {
                        "name": path.name,
                        "size": path.stat().st_size,
                        "browser_download_url": f"{base_url}/{path.name}",
                    }
                ],
            }
        )
    return result


def main() -> None:
    if len(sys.argv) not in (2, 3):
        sys.exit(__doc__)
    directory = Path(sys.argv[1])
    port = int(sys.argv[2]) if len(sys.argv) == 3 else 8099

    class Handler(SimpleHTTPRequestHandler):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, directory=str(directory), **kwargs)

        def do_GET(self):
            if self.path.split("?")[0] != "/releases":
                super().do_GET()
                return
            body = json.dumps(releases(directory, f"http://{self.headers['Host']}"))
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(body.encode())

    # Only this computer: the phone gets here through `adb reverse`.
    print(f"http://localhost:{port}/releases")
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


if __name__ == "__main__":
    main()

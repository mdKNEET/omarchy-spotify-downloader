"""Runs spotdl with a disk cache for Spotify's web player hashes.

Must run with the Python of the spotdl install itself (see download-job.sh).

spotdl looks up links through spotapi, which on every start downloads all of
the web player's JavaScript bundles just to read a table of query hashes from
them: around twelve seconds per job. The main bundle's url changes whenever
Spotify ships a new player, so it is an exact cache key.

If anything here does not fit the installed version, spotdl runs unchanged.
"""

import functools
import hashlib
import json
import os
import re
import sys
import tempfile
import time
from pathlib import Path

CACHE = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "spotify-downloader"
MAX_AGE = 7 * 24 * 3600
ENTRY = re.compile(r'"(\w+)","(query|mutation)","([0-9a-f]{64})"')


def load(path):
    try:
        if time.time() - path.stat().st_mtime > MAX_AGE:
            return ""
        entries = json.loads(path.read_text(encoding="utf-8"))
        text = "\n".join(f'"{name}","{kind}","{value}"' for name, kind, value in entries)
        return text if len(ENTRY.findall(text)) == len(entries) > 0 else ""
    except (OSError, ValueError, TypeError):
        return ""


def save(path, text):
    entries = ENTRY.findall(text)
    if "getTrack" not in {name for name, _, _ in entries}:
        return
    try:
        CACHE.mkdir(parents=True, exist_ok=True)
        handle, temporary = tempfile.mkstemp(dir=CACHE, prefix=".hashes.")
        with os.fdopen(handle, "w", encoding="utf-8") as file:
            json.dump(entries, file)
        os.replace(temporary, path)
        for old in CACHE.glob("hashes-*.json"):
            if old != path:
                old.unlink(missing_ok=True)
    except OSError:
        pass


def install_cache():
    from spotapi.client import BaseClient

    original = BaseClient.get_sha256_hash

    @functools.wraps(original)
    def cached(self):
        if not isinstance(self.js_pack, str):
            self.get_session()
        if not isinstance(self.js_pack, str) or not self.js_pack:
            return original(self)
        key = hashlib.sha256(self.js_pack.encode()).hexdigest()[:16]
        path = CACHE / f"hashes-{key}.json"
        text = load(path)
        if text:
            self.raw_hashes = text
            return None
        original(self)
        save(path, str(self.raw_hashes))
        return None

    BaseClient.get_sha256_hash = cached


if __name__ == "__main__":
    try:
        install_cache()
    except Exception:  # pylint: disable=broad-except
        pass
    from spotdl import console_entry_point

    sys.argv[0] = "spotdl"
    sys.exit(console_entry_point())

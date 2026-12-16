"""Print a private, Freefall-only Codex Fast launcher setting for config.toml."""

import json
import os
import shlex
import shutil
import tempfile
from pathlib import Path

from freefall.providers.chatgpt import trusted_executable


def install(home: Path, binary: str) -> Path:
    if not binary or not trusted_executable(binary):
        raise SystemExit("Install Codex in a trusted directory and run codex login first.")
    folder = home / "Library/Application Support/Freefall/Codex"
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    target = folder / "freefall-codex-fast"
    # Preserve the selected Node installation when Codex was installed with npm.
    command = f"""#!/bin/sh
set -eu
export PATH={shlex.quote(str(Path(binary).parent))}:"$PATH"
if [ "${{1-}}" = app-server ]; then
    set -- "$@" -c 'service_tier="fast"'
fi
exec {shlex.quote(binary)} "$@"
"""
    with tempfile.NamedTemporaryFile("w", dir=folder, delete=False) as f:
        f.write(command)
        os.fchmod(f.fileno(), 0o700)
    Path(f.name).replace(target)
    return target


if __name__ == "__main__":
    wrapper = install(Path.home(), shutil.which("codex") or "")
    print(f"codex_bin = {json.dumps(str(wrapper))}")

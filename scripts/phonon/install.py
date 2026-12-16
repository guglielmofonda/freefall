"""Install the optional, single-user Phonon speech service on Apple silicon."""

import os
import platform
import plistlib
import shutil
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
LABEL = "local.freefall.phonon"


def launch_agent(root, log):
    return {
        "Label": LABEL,
        "ProcessType": "Interactive",
        "ProgramArguments": [
            str(root / "venv/bin/python"),
            "-I",
            "-B",
            str(root / "phonon.py"),
        ],
        "Sockets": {
            "Speech": {
                "SockFamily": "IPv4",
                "SockNodeName": "127.0.0.1",
                "SockPassive": True,
                "SockServiceName": "8178",
                "SockType": "stream",
            }
        },
        "StandardErrorPath": str(log),
    }


def install(home):
    root = home / "Library/Application Support/Freefall/Phonon"
    log = home / "Library/Logs/Freefall/phonon.log"
    plist = home / "Library/LaunchAgents" / f"{LABEL}.plist"
    agent = launch_agent(root, log)
    if plist.exists() and plistlib.loads(plist.read_bytes()) != agent:
        raise SystemExit(f"Another installation owns {plist}. No changes made.")
    domain = f"gui/{os.getuid()}"
    job = f"{domain}/{LABEL}"
    loaded = (
        subprocess.run(
            ["launchctl", "print", job], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        ).returncode
        == 0
    )
    if loaded and not plist.exists():
        raise SystemExit(f"Another service owns {job}. No changes made.")
    python = root / "venv/bin/python"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not python.exists():
        subprocess.run(["uv", "venv", "--python", "3.12", root / "venv"], check=True)
    subprocess.run(
        ["uv", "pip", "install", "--python", python, "-r", HERE / "requirements.txt"],
        check=True,
    )
    # Populate the model cache once. The service runs with network downloads disabled.
    subprocess.run(
        [python, "-I", "-B", "-c", 'import fermion; fermion.load_speech("phonon-2.5-en")'],
        env={**os.environ, "FERMION_P2_FAST": "dense16"},
        check=True,
    )
    log.parent.mkdir(parents=True, exist_ok=True)
    plist.parent.mkdir(parents=True, exist_ok=True)
    book = root / "Vocabulary.txt"
    if not book.exists():
        shutil.copyfile(HERE / "Vocabulary.example.txt", book)
    shutil.copyfile(HERE / "phonon.py", root / "phonon.py")
    if not plist.exists():
        with plist.open("xb") as f:
            plistlib.dump(agent, f)
    if loaded:
        subprocess.run(["launchctl", "kickstart", "-k", job], check=True)
    else:
        subprocess.run(["launchctl", "bootstrap", domain, plist], check=True)
    print(f"Phonon is installed. Edit your private vocabulary at {book}")


if __name__ == "__main__":
    if platform.system() != "Darwin" or platform.machine() != "arm64":
        raise SystemExit("This optional installer requires an Apple silicon Mac.")
    os.umask(0o077)
    install(Path.home())

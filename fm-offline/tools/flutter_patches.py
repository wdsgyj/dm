"""Apply ordered Flutter patches with exact input/output identities."""

import json
from pathlib import Path
import subprocess

from import_flutter import ROOT, digest


def identity(path):
    """None denotes an absent file, including before a patch creates it."""
    if path.is_symlink():
        raise RuntimeError("Unexpected symlink patch target: " + str(path))
    if not path.exists():
        return None
    if not path.is_file():
        raise RuntimeError("Patch target is not a regular file: " + str(path))
    return digest(path)


def apply(flutter):
    directory = ROOT / "required/patches"
    manifest = json.loads((directory / "manifest.json").read_text())
    patches = manifest["patches"]
    states = [{}]
    for entry in patches:
        patch = directory / entry["file"]
        if digest(patch) != entry["sha256"]:
            raise RuntimeError("Flutter patch checksum mismatch: " + entry["file"])
        for name, hashes in entry["files"].items():
            if Path(name).is_absolute() or ".." in Path(name).parts:
                raise RuntimeError("Invalid patch target: " + name)
            if name not in states[0]:
                for state in states:
                    state[name] = hashes["before_sha256"]
        state = dict(states[-1])
        for name, hashes in entry["files"].items():
            if state[name] != hashes["before_sha256"]:
                raise RuntimeError("Flutter patch order mismatch: " + entry["file"])
            state[name] = hashes["after_sha256"]
        states.append(state)
    current = {name: identity(flutter / name) for name in states[0]}
    candidates = [i for i, state in enumerate(states) if current == state]
    if not candidates:
        raise RuntimeError("Unexpected Flutter changes; no verified patch boundary matches")
    start = max(candidates)
    for index, entry in enumerate(patches[start:], start=start):
        command = ["git", "-C", str(flutter), "apply", "--whitespace=error"]
        patch = str(directory / entry["file"])
        subprocess.run([*command, "--check", patch], check=True)
        subprocess.run([*command, patch], check=True)
        actual = {name: identity(flutter / name) for name in states[index + 1]}
        if actual != states[index + 1]:
            raise RuntimeError("Flutter patch output mismatch: " + entry["file"])
    return patches

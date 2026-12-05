"""Stage the frontend dispatcher without losing its canonical SDK identity."""

import os
from pathlib import Path
import sys


def main():
    source = Path(sys.argv[1]).resolve(strict=True)
    destination = Path(sys.argv[2]).absolute()
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.is_symlink() and destination.resolve() == source:
        return
    temporary = destination.with_name(destination.name + ".fm-link")
    if temporary.is_symlink():
        temporary.unlink()
    temporary.symlink_to(os.path.relpath(source, destination.parent))
    os.replace(temporary, destination)


if __name__ == "__main__":
    main()

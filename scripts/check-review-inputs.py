"""Check only file metadata before a reviewer credential is used."""
from pathlib import Path
import sys


def inside_checkout(path, checkout):
    # samefile also recognizes aliases on case-insensitive volumes.
    return any(parent.exists() and parent.samefile(checkout) for parent in (path, *path.parents))


checkout = Path(sys.argv[1]).resolve(strict=True)
try:
    for arg in sys.argv[2:]:
        if not arg:
            continue
        path = Path(arg).absolute()
        target = path.resolve()
        if inside_checkout(path, checkout) or inside_checkout(target, checkout):
            sys.exit("error: credential inputs must be outside the consumer checkout")
        if target.exists() and target.stat().st_nlink != 1:
            sys.exit("error: credential inputs must have a single hard link")
except (OSError, RuntimeError):
    sys.exit("error: cannot resolve credential input location")

"""Compatibility shim forwarding to `scripts.split_opt.outliner_suffix`."""

from __future__ import annotations

import pathlib
import sys

if __package__ in (None, ""):
    _REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
    if str(_REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(_REPO_ROOT))

from scripts.split_opt import outliner_suffix as _impl

if __name__ != "__main__":
    sys.modules[__name__] = _impl

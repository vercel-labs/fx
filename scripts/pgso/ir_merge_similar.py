#!/usr/bin/env python3
"""Compatibility shim forwarding to `scripts.split_opt.ir_merge_similar`."""

from __future__ import annotations

import pathlib
import sys

if __package__ in (None, ""):
    _REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
    if str(_REPO_ROOT) not in sys.path:
        sys.path.insert(0, str(_REPO_ROOT))

from scripts.split_opt import ir_merge_similar as _impl

if __name__ == "__main__":
    main = _impl.main
    raise SystemExit(main())
else:
    sys.modules[__name__] = _impl

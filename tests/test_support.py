"""Resolve the exact executable under test for either documented build path."""
import os
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def binary_path():
    explicit = os.environ.get("NIM_COMMANDER_BIN")
    if explicit:
        path = Path(explicit).expanduser().resolve()
        if path.is_file() and os.access(path, os.X_OK):
            return path
        raise SystemExit(f"NIM_COMMANDER_BIN is not executable: {path}")
    for name in ("nim-commander", "nim_commander"):
        path = ROOT / name
        if path.is_file() and os.access(path, os.X_OK):
            return path
    raise SystemExit("Build nim-commander or nim_commander first, or set NIM_COMMANDER_BIN")


BIN = binary_path()
EXPECTED_NIM = os.environ.get("NIM_COMMANDER_EXPECTED_NIM", "2.4.4")

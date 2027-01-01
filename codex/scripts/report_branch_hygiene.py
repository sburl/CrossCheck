#!/usr/bin/env python3
"""Run the shared branch hygiene helper."""
import runpy
from pathlib import Path

if __name__ == "__main__":
    runpy.run_path(str(Path(__file__).resolve().parents[2] / "scripts" / Path(__file__).name), run_name="__main__")

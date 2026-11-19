"""Read architecture-owned tool and reference-board settings."""
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TARGETS = json.loads((ROOT / "arch" / "targets.json").read_text())

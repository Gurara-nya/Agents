"""Allow discovery with server as the test root and use the in-tree ACP adapter."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "agy_acp"))

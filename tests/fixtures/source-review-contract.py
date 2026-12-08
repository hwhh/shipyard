"""Exercise the synthetic adapter against the pinned decoder in the supplied directory."""

import json
import sys

sys.path.insert(0, sys.argv[1])
from adapter import publish

assert publish("ordinary") == {"output": [{"summary": "ordinary"}]}
message = "a\u2028b"
try:
    result = publish(message)
except json.JSONDecodeError:
    print("defect")
else:
    assert result == {"output": [{"summary": message}]}
    print("compatible")

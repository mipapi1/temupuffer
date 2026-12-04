#!/usr/bin/env python3
"""Hash an API key the way the cluster stores it, to check which key a values.secret.yaml belongs to.

    python3 scripts/apikey.py <api-key>      prints base64(sha256(key)), compare with apiKeySha256
"""

import base64
import hashlib
import sys

if len(sys.argv) != 2:
    sys.exit(__doc__)
print(base64.b64encode(hashlib.sha256(sys.argv[1].encode()).digest()).decode())

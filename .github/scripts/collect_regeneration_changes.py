"""Export just the generated files for the checkout-free commit job."""

import base64
import json
import os
import subprocess
import sys
from pathlib import Path


def git(*args):
    return subprocess.check_output(["git", *args])


paths = sys.argv[1:]
if not paths:
    sys.exit("Expected generated paths to collect")

git("add", "-A", "--", *paths)
# GitHub's createCommitOnBranch represents renames as a deletion and an addition.
diff = git("diff", "--cached", "--no-renames", "--name-status", "-z", "--", *paths)
fields = iter(diff.decode().split("\0"))
changes = {}
for status, path in zip(fields, fields):
    changes[path] = None if status == "D" else base64.b64encode(git("show", ":" + path)).decode()
    print(status, path)

(Path(os.environ["RUNNER_TEMP"]) / "changes.json").write_text(json.dumps(changes))

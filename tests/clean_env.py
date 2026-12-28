"""Start a Python test once more, without anything of the person who runs it.

Importing this module does it, so a test that runs by itself imports it before the
other files of this folder. See lib/clean-env.sh, which keeps the process ID and marks it.
"""

import os
import sys
from pathlib import Path

if os.environ.pop("TEST_ENV_CLEAN_PID", "") != str(os.getpid()):
    START = str(Path(__file__).resolve().parent / "lib" / "clean-env.sh")
    # With the options of Python and `-m unittest`, which sys.argv does not have.
    # Before Python 3.10 it is all there is.
    COMMAND = getattr(sys, "orig_argv", ["", *sys.argv])[1:]
    os.execv(START, [START, "--run", sys.executable, *COMMAND])

"""Launch external tools with their system libraries and an owned POSIX process group."""

import asyncio
import os
import signal
import sys
from weakref import WeakKeyDictionary


_groups = WeakKeyDictionary()


def external_environment(env=None):
    child = dict(os.environ if env is None else env)
    if sys.platform == "linux" and getattr(sys, "frozen", False):
        # PyInstaller prepends its library directory and records the pre-launch value.
        if "LD_LIBRARY_PATH_ORIG" in child:
            child["LD_LIBRARY_PATH"] = child["LD_LIBRARY_PATH_ORIG"]
        else:
            child.pop("LD_LIBRARY_PATH", None)
    return child


async def spawn_external(*args, env=None, **options):
    new_group = os.name == "posix"
    proc = await asyncio.create_subprocess_exec(
        *args, env=external_environment(env), start_new_session=new_group, **options
    )
    if new_group:
        _groups[proc] = proc.pid
    return proc


def kill_owned_process(proc):
    """Release even descendants holding pipes open after the group leader has exited."""
    group = _groups.pop(proc, None)
    try:
        if group is not None:
            os.killpg(group, signal.SIGKILL)
        elif proc.returncode is None:
            proc.kill()
    except ProcessLookupError:
        pass

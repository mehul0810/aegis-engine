#!/usr/bin/env python3
"""Run a packaging phase with a deadline and process-group cleanup."""

import argparse
import math
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time


DEFAULT_BUILD_TIMEOUT = 900.0
DEFAULT_SIGN_TIMEOUT = 120.0
DEFAULT_RELOCATION_TIMEOUT = 60.0
TERMINATION_GRACE = 0.2


class PhaseError(RuntimeError):
    """A packaging command failed or exceeded its deadline."""


class PhaseTimeout(PhaseError):
    def __init__(self, phase, timeout, elapsed, command, cwd):
        self.phase = phase
        self.timeout = timeout
        self.elapsed = elapsed
        self.command = command
        self.cwd = cwd
        super().__init__(
            f"{phase} timed out after {timeout:g}s "
            f"({elapsed:.2f}s elapsed including child cleanup); "
            f"stopped child process group; cwd={cwd}; command={shlex.join(command)}"
        )


class PhaseFailure(PhaseError):
    def __init__(self, phase, returncode, command, cwd):
        self.phase = phase
        self.returncode = returncode
        self.command = command
        self.cwd = cwd
        super().__init__(
            f"{phase} exited with status {returncode}; "
            f"cwd={cwd}; command={shlex.join(command)}"
        )


def positive_seconds(value):
    try:
        seconds = float(value)
    except (TypeError, ValueError) as exc:
        raise ValueError("timeout must be a positive finite number of seconds") from exc
    if not math.isfinite(seconds) or seconds <= 0:
        raise ValueError("timeout must be a positive finite number of seconds")
    return seconds


def timeout_argument(value):
    try:
        return positive_seconds(value)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(str(exc)) from exc


def _stop_process_group(process):
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    # Keep the leader unreaped during the grace window so its process-group ID
    # cannot be reused before the final signal reaches remaining descendants.
    time.sleep(TERMINATION_GRACE)
    # The direct child may exit while one of its descendants ignores SIGTERM.
    # Signal the group again after the grace window so the whole phase is stopped.
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        # macOS may report EPERM when the remaining group member is only the
        # unreaped child, which is already stopped and will be reaped below.
        pass
    process.wait()


def run_phase(phase, command, *, cwd=None, env=None, timeout, capture_stdout=False, stdout_target=None):
    timeout = positive_seconds(timeout)
    command = tuple(os.fsdecode(os.fspath(part)) for part in command)
    if not command:
        raise ValueError("phase command must not be empty")
    cwd_text = str(Path(cwd).absolute()) if cwd is not None else str(Path.cwd())
    started = time.monotonic()
    print(
        f"Starting {phase} (deadline {timeout:g}s; cwd={cwd_text}; "
        f"command={shlex.join(command)})",
        file=sys.stderr,
        flush=True,
    )
    try:
        process = subprocess.Popen(
            command,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE if capture_stdout else stdout_target,
            start_new_session=True,
            text=True,
        )
    except OSError as exc:
        raise PhaseError(
            f"{phase} could not start ({exc}); cwd={cwd_text}; "
            f"command={shlex.join(command)}"
        ) from exc

    try:
        stdout, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        _stop_process_group(process)
        stdout, _ = process.communicate()
        if stdout:
            sys.stderr.write(stdout)
            sys.stderr.flush()
        raise PhaseTimeout(
            phase,
            timeout,
            time.monotonic() - started,
            command,
            cwd_text,
        ) from exc
    except KeyboardInterrupt:
        _stop_process_group(process)
        print(
            f"Interrupted {phase}; stopped child process group; "
            f"cwd={cwd_text}; command={shlex.join(command)}",
            file=sys.stderr,
            flush=True,
        )
        raise

    if process.returncode != 0:
        if stdout:
            sys.stderr.write(stdout)
            sys.stderr.flush()
        raise PhaseFailure(phase, process.returncode, command, cwd_text)

    elapsed = time.monotonic() - started
    print(f"Completed {phase} in {elapsed:.2f}s", file=sys.stderr, flush=True)
    return stdout

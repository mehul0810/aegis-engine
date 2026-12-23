#!/usr/bin/env python3
"""Run a packaging phase with a deadline and process-group cleanup."""

import argparse
import locale
import math
import os
from pathlib import Path
import selectors
import shlex
import signal
import subprocess
import sys
import time


DEFAULT_BUILD_TIMEOUT = 900.0
DEFAULT_SIGN_TIMEOUT = 120.0
DEFAULT_RELOCATION_TIMEOUT = 60.0
TERMINATION_GRACE = 0.2
DEFAULT_CAPTURE_LIMIT = 65536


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


class PhaseOutputLimit(PhaseError):
    def __init__(self, phase, limit):
        super().__init__(f"{phase} exceeded its {limit}-byte output limit; stopped child process group")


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
    except (ProcessLookupError, PermissionError):
        # macOS may report EPERM for an already-exited unreaped leader.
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


def run_phase(phase, command, *, cwd=None, env=None, timeout, capture_stdout=False, stdout_target=None,
              max_stdout_bytes=None, stdin_target=None, stderr_target=None, quiet=False):
    timeout = positive_seconds(timeout)
    command = tuple(os.fsdecode(os.fspath(part)) for part in command)
    if not command:
        raise ValueError("phase command must not be empty")
    if capture_stdout and stdout_target is not None:
        raise ValueError("capture and output target are mutually exclusive")
    if capture_stdout and max_stdout_bytes is None:
        max_stdout_bytes = DEFAULT_CAPTURE_LIMIT
    if max_stdout_bytes is not None and (type(max_stdout_bytes) is not int or max_stdout_bytes <= 0
                                          or not (capture_stdout or stdout_target is not None)):
        raise ValueError("output limit requires a positive byte count and destination")
    cwd_text = str(Path(cwd).absolute()) if cwd is not None else str(Path.cwd())
    started = time.monotonic()
    if not quiet:
        print(f"Starting {phase} (deadline {timeout:g}s; cwd={cwd_text}; command={shlex.join(command)})",
              file=sys.stderr, flush=True)
    try:
        process = subprocess.Popen(
            command,
            cwd=cwd,
            env=env,
            stdin=stdin_target,
            stderr=stderr_target,
            stdout=subprocess.PIPE if max_stdout_bytes is not None else stdout_target,
            start_new_session=True,
            text=max_stdout_bytes is None,
        )
    except OSError as exc:
        raise PhaseError(
            f"{phase} could not start ({exc}); cwd={cwd_text}; "
            f"command={shlex.join(command)}"
        ) from exc

    stdout = None
    reaped = False
    try:
        if max_stdout_bytes is None:
            stdout, _ = process.communicate(timeout=timeout)
            reaped = True
        else:
            # Read at most one byte beyond the cap, never write that byte to
            # the destination. The pipe also bounds child output while waiting.
            captured = bytearray() if capture_stdout else None
            count = 0
            deadline = started + timeout
            with selectors.DefaultSelector() as selector:
                selector.register(process.stdout, selectors.EVENT_READ)
                while True:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0 or not selector.select(remaining):
                        raise subprocess.TimeoutExpired(command, timeout)
                    chunk = os.read(process.stdout.fileno(), min(65536, max_stdout_bytes - count + 1))
                    if not chunk:
                        break
                    count += len(chunk)
                    if count > max_stdout_bytes:
                        raise PhaseOutputLimit(phase, max_stdout_bytes)
                    if captured is not None:
                        captured.extend(chunk)
                    else:
                        if stdout_target.write(chunk) != len(chunk):
                            raise OSError("short output write")
            if captured is not None:
                stdout = captured.decode(locale.getpreferredencoding(False))
                stdout = stdout.replace("\r\n", "\n").replace("\r", "\n")
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise subprocess.TimeoutExpired(command, timeout)
            process.wait(timeout=remaining)
            reaped = True
            process.stdout.close()
    except PhaseOutputLimit:
        _stop_process_group(process)
        process.stdout.close()
        raise
    except subprocess.TimeoutExpired as exc:
        _stop_process_group(process)
        if max_stdout_bytes is None:
            stdout, _ = process.communicate()
        else:
            process.stdout.close()
        if stdout and not quiet:
            sys.stderr.write(stdout)
            sys.stderr.flush()
        raise PhaseTimeout(
            phase,
            timeout,
            time.monotonic() - started,
            command,
            cwd_text,
        ) from exc
    except BaseException:
        if not reaped:
            _stop_process_group(process)
        if process.stdout is not None:
            process.stdout.close()
        if not quiet:
            print(f"Interrupted {phase}; stopped child process group; cwd={cwd_text}; command={shlex.join(command)}",
                  file=sys.stderr, flush=True)
        raise

    if process.returncode != 0:
        if stdout and not quiet:
            sys.stderr.write(stdout)
            sys.stderr.flush()
        raise PhaseFailure(phase, process.returncode, command, cwd_text)

    elapsed = time.monotonic() - started
    if not quiet:
        print(f"Completed {phase} in {elapsed:.2f}s", file=sys.stderr, flush=True)
    return stdout

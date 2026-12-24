#!/usr/bin/env python3
"""Publish only fixed DVT diagnostics from a private test log; require real content success."""

import os
import re
import stat
import sys
from pathlib import Path


def public_lines(lines: list[str]) -> list[str]:
    """Discard compiler/test errors and captured values, including paths and identifiers."""
    stages = "|".join((
        "runnerEntered", "executionAllocated", "validationStarted", "validationCompleted", "validationFailed",
        "processConfigured", "launchStarted", "launchReturned", "launchFailed", "deadlineScheduled",
        "deadlineCallbackEntered", "deadlineLockAcquired", "deadlineFired", "cancellationRequested",
        "terminationRequested", "terminationSignalReturned", "forceTerminationRequested", "processTerminated",
        "stdoutClosed", "stderrClosed", "outputDrainDeadlineFired", "resultReady", "resultPublished",
        "commandEntered", "commandCreated", "readyWaitEntered", "readyWaitReturned", "readyWaitThrew",
        "stopEntered", "controlWritten", "acknowledgementReturned", "taskJoinEntered", "taskJoined", "controlClosed",
        "prepared", "runner_returned", "runner_threw", "producer_stop_entered", "producer_stop_returned", "finished",
    ))
    kinds = "none|timedOut|cancelled|commandFailed|fileSystem|protocolViolation|internalInconsistency|toolMissing|permissionDenied|other"
    patterns: tuple[re.Pattern[str], ...] = tuple(re.compile(pattern) for pattern in (
        rf"\[dvt timing\] scope=(runner|wrapper|compile_runner|compile_wrapper|producer_runner|producer_wrapper) stage=({stages}) elapsed_ns=[0-9]{{1,20}}",
        r"\[dvt producer\] snap=(startup|stopped) ready=(true|false) announced=(true|false) emitted=[0-9]{1,9} finished=(true|false) ended=(true|false)",
        r"\[dvt producer\] snap=(startup|stopped) stdout_bytes=[0-9]{1,9} stderr_bytes=[0-9]{1,9} termination=(none|exit|signal) natural_exit=(true|false)",
        rf"\[dvt producer\] snap=(startup|stopped) caught=({kinds}) stored=({kinds}) origin=(none|protocol|stream|unexpectedExit)",
        rf"\[dvt producer\] snap=(startup|stopped) stop=(none|pending|success|failure) at=(none|controlWrite|acknowledgement|naturalExit|storedFailure|controlClose) kind=({kinds}) joined=(true|false) closed=(true|false) close_kind=({kinds})",
        r"\[dvt diagnostic\] phase=producer (ready=true|finished=true) emitted=[0-9]{1,9}( stderr_bytes=[0-9]{1,9})?",
        r"\[dvt diagnostic\] phase=record started=(true|false) notification_cancel_status=[0-9]{1,10}",
        r"\[dvt diagnostic\] phase=(record|contents|export) termination=(exit|signal)_-?[0-9]{1,3} stdout_bytes=[0-9]{1,9} stderr_bytes=[0-9]{1,9} stdout_truncated=(true|false) stderr_truncated=(true|false) ready_with_issues=(true|false)",
        r"\[dvt diagnostic\] phase=record trace_present=(true|false|unknown)",
        r"\[dvt diagnostic\] phase=(record|contents|export) thrown_kind=(timedOut|cancelled|toolMissing|commandFailed|permissionDenied|internalInconsistency|other)",
        r"\[dvt validation\] phase=(metadata|compile|boot|producer|capture|cleanup) (started|completed|failed)",
        r"\[dvt validation\] failure_kind=(deviceNotFound|deviceDisconnected|notPaired|toolMissing|timedOut|cancelled|commandFailed|fileSystem|invalidInput|internalInconsistency|other)",
        r"\[dvt validation\] runtime_version=[0-9.]{1,24} runtime_build=[A-Za-z0-9]{1,24}",
        r"\[dvt validation\] toc_verified=true export_verified=true",
        r"\[dvt validation\] content_verified=true data_rows=[0-9]{1,9} known_rows=[0-9]{1,9} structured_known_rows=[0-9]{1,9}",
    ))
    return [line for line in lines if len(line) <= 256 and any(pattern.fullmatch(line) for pattern in patterns)]


def main() -> int:
    """The original test status and explicit post-cleanup marker are both required."""
    if len(sys.argv) != 3 or re.fullmatch(r"[0-9]{1,3}", sys.argv[2]) is None:
        print("[dvt validation] log_input_invalid=true")
        return 1
    path = Path(sys.argv[1])
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK)
        with os.fdopen(descriptor, "rb") as source:
            metadata = os.fstat(source.fileno())
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > 16 * 1024 * 1024:
                print("[dvt validation] log_input_invalid=true")
                return 1
            raw = source.read(16 * 1024 * 1024 + 1)
        if len(raw) > 16 * 1024 * 1024:
            print("[dvt validation] log_input_invalid=true")
            return 1
        lines = raw.decode("utf-8", errors="replace").splitlines()
    except OSError as error:
        print(f"[dvt validation] log_read_failed=true errno={error.errno}")
        return 1
    published = public_lines(lines)
    if len(published) > 127:
        print("[dvt validation] diagnostic_limit_exceeded=true")
        return 1
    for line in published:
        print(line)
    status = int(sys.argv[2])
    verified = any(line.startswith("[dvt validation] content_verified=true ") for line in published)
    print(f"[dvt validation] test_exit_status={status} redacted_lines={len(lines) - len(published)}")
    return 0 if status == 0 and verified else 1


if __name__ == "__main__":
    sys.exit(main())

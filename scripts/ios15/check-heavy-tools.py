#!/usr/bin/env python3
"""Focused source contracts plus optional Foundation-only Swift behavior tests."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ADMISSION = ROOT / "src/ios/Agent/Chat/HeavyToolAdmission.swift"
VIEW_MODEL = ROOT / "src/ios/Agent/Chat/AIChatViewModel.swift"
CONCURRENT = ROOT / "src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift"
SWIFT_CHECKS = Path(__file__).resolve().parent / "tests/HeavyToolAdmissionChecks.swift"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def main() -> int:
    source = ADMISSION.read_text(encoding="utf-8")
    vm = VIEW_MODEL.read_text(encoding="utf-8")
    concurrent = CONCURRENT.read_text(encoding="utf-8")

    require("import Foundation" in source and "import UIKit" not in source,
            "admission controller must remain Foundation-only")
    require("DispatchSource.makeMemoryPressureSource" in source,
            "memory-pressure source missing")
    require("ProcessInfo.thermalStateDidChangeNotification" in source,
            "thermal-state notification missing")
    require("static let shared = HeavyToolAdmission()" in source,
            "cross-session singleton missing")
    require("maxConcurrentHeavy: Int = 2" in source,
            "default process-wide heavy budget must be two")
    require("if memoryPressure == .critical || thermalLevel == .critical { return 0 }" in source
            and "return min(maximumConcurrentHeavy, 1)" in source,
            "critical pause / degraded capacity policy missing")
    require("withTaskCancellationHandler" in source and "Task.sleep(nanoseconds:" in source,
            "cancellation and queue timeout protections missing")
    require("logger" not in source and "print(" not in source,
            "admission controller must not log command details")
    require('"build_project"' in source and '"ffmpeg"' in source and '"tar"' in source,
            "build, video, and archive classifications missing")
    require('executable.hasPrefix("python")' in source and "computeMarkers.contains(where:" in source,
            "Python must require a known compute marker")

    marker = "// Concurrent tool dispatch with maxConcurrentTools in-flight cap."
    start = vm.find(marker)
    end = vm.find("let batchEnded = PerfProbe.pipelineTick()", start)
    require(start >= 0 and end > start, "target dispatch block not found")
    dispatch = vm[start:end]
    require("Self.maxConcurrentTools" in dispatch, "per-turn cap was not preserved")
    require("orderedToolEntries = toolEntries.enumerated().map" in dispatch
            and "}.sorted { lhs, rhs in" in dispatch
            and "if lhs.isHeavy != rhs.isHeavy { return !lhs.isHeavy }" in dispatch,
            "light-first scheduling is missing")
    require("HeavyToolAdmission.shared.acquire()" in dispatch and ".release()" in dispatch,
            "heavy permit lifecycle is not wired into dispatch")
    require("outcomesByIndex[pair.0]" in dispatch, "indexed result collection was removed")
    require("static let maxConcurrentTools = 10" in concurrent,
            "existing maxConcurrentTools=10 contract changed")

    swiftc = shutil.which("swiftc")
    if swiftc:
        with tempfile.TemporaryDirectory(prefix="heavy-tool-admission-") as temp:
            binary = Path(temp) / "checks"
            subprocess.run([swiftc, "-swift-version", "5", "-parse-as-library", str(ADMISSION), str(SWIFT_CHECKS),
                            "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
        print("heavy-tool source contracts and Swift Foundation behavior checks passed")
    else:
        print("heavy-tool source contracts passed; Swift behavior checks skipped (swiftc unavailable)")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (AssertionError, OSError, subprocess.CalledProcessError) as error:
        print(f"check-heavy-tools: {error}", file=sys.stderr)
        raise SystemExit(1)

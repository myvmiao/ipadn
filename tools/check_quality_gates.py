#!/usr/bin/env python3
"""Automated anti-regression quality gates for iPadn (Waves 1-4 guardrails).

Run locally or via `scripts/publish_release.py --mode prepare` to fail fast
whenever a change regresses iOS 16-27 compatibility, 120Hz performance/state
isolation, flat monochrome UI standards, or compliance wording.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP_DIR = ROOT / "iPadn-iOS" / "iPadn"
VIEWS_DIR = APP_DIR / "Views"
TFKIT_DIR = ROOT / "iPadn-iOS" / "TestFlightKit"
L10N_FILE = APP_DIR / "Resources" / "Localizable.xcstrings"

SwiftFile = tuple[Path, str]


def strip_swift_comments(text: str) -> str:
    """Strip // and /* */ comments while preserving line numbers."""
    out: list[str] = []
    i = 0
    n = len(text)
    in_str = False
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_str = False
            i += 1
            continue
        if ch == '"':
            in_str = True
            out.append(ch)
            i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            i += 2
            depth = 1
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def collect_swift_files(*dirs: Path) -> list[SwiftFile]:
    files: list[SwiftFile] = []
    for base in dirs:
        if not base.is_dir():
            continue
        for p in sorted(base.rglob("*.swift")):
            files.append((p, p.read_text(encoding="utf-8")))
    return files


def find_line_hits(code_no_comments: str, pattern: re.Pattern[str]) -> list[tuple[int, str]]:
    hits: list[tuple[int, str]] = []
    for idx, line in enumerate(code_no_comments.splitlines(), start=1):
        if pattern.search(line):
            hits.append((idx, line.strip()))
    return hits


def extract_struct_body(code: str, struct_name: str) -> str:
    m = re.search(rf"\bstruct\s+{re.escape(struct_name)}\b[^{{]*\{{", code)
    if not m:
        return ""
    start = m.end() - 1
    depth = 0
    for i in range(start, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return code[start : i + 1]
    return code[start:]


def main() -> int:
    failures: list[str] = []
    app_files = collect_swift_files(APP_DIR, TFKIT_DIR)
    view_files = collect_swift_files(VIEWS_DIR)

    # 1. Global forbidden APIs (self-signed iOS, iOS 16-27 weak-symbol & lifecycle safety)
    global_forbidden: list[tuple[str, re.Pattern[str], set[str]]] = [
        ("SwiftUI .fileImporter is broken under self-signing (use DocumentImportPicker)", re.compile(r"\.fileImporter\s*\("), set()),
        ("SwiftUI PhotosPicker hard-links _PhotosUI_SwiftUI & crashes iOS 27.3+ (use PhotoLibraryImagePicker)", re.compile(r"\bPhotosPicker(?:Item)?\b"), set()),
        ("Bottom .confirmationDialog is forbidden (use centered .actionConfirmation)", re.compile(r"\.confirmationDialog\s*\("), set()),
        ("UnevenRoundedRectangle breaks iOS 16 weak-link gate", re.compile(r"\bUnevenRoundedRectangle\b"), set()),
        ("Raw .onGeometryChange breaks iOS 16/17 (use .compatibleOnGeometryChange)", re.compile(r"\.onGeometryChange\s*\("), set()),
        ("Deprecated UIScreen.main is forbidden in views/services (use active UIWindowScene)", re.compile(r"\bUIScreen\.main\b"), set()),
        ("Direct isIdleTimerDisabled write bypasses IdleTimerCoordinator", re.compile(r"\.isIdleTimerDisabled\s*="), {"Models.swift"}),
        ("Legacy TestFlight web-banner KVC hack must not return", re.compile(r"\b(?:TFHeroChromeConfigurator|TFHeroAmbientBackground)\b"), set()),
    ]

    for path, raw in app_files:
        clean = strip_swift_comments(raw)
        for reason, rx, allow in global_forbidden:
            if path.name in allow:
                continue
            for lineno, snippet in find_line_hits(clean, rx):
                rel = path.relative_to(ROOT).as_posix()
                failures.append(f"[API] {rel}:{lineno}: {reason} -> {snippet}")

    # 2. Protocol & UA guardrail: forbid Oasis/ TFConstants.agent in GSA/Store/Download paths
    gsa_store_files = {"TFGSA.swift", "TFLogin.swift", "TFDownload.swift"}
    for path, raw in app_files:
        if path.name not in gsa_store_files:
            continue
        clean = strip_swift_comments(raw)
        for lineno, snippet in find_line_hits(clean, re.compile(r"\bTFConstants\.agent\b")):
            rel = path.relative_to(ROOT).as_posix()
            failures.append(f"[PROTO] {rel}:{lineno}: Forbidden Oasis/ UA (TFConstants.agent) in GSA/Store path -> {snippet}")

    # 3. UI/UX view-layer guardrails (flat brand mark, RTL-safe chevrons, compliance wording)
    view_forbidden: list[tuple[str, re.Pattern[str], set[str]]] = [
        ('Hardcoded Image("BrandMark") uses 3D icon (use BrandMark / FlatBrandMark)', re.compile(r'Image\s*\(\s*"BrandMark"\s*\)'), set()),
        ('Non-RTL "chevron.right" is forbidden (use DisclosureChevron or "chevron.forward")', re.compile(r'"chevron\.right"'), set()),
        ("Forbidden internal term in user-facing UI", re.compile(r"installation_proxy|私密群|私群|标准版与精简版|统一在爱发电发布|按月赞助"), set()),
    ]
    for path, raw in view_files:
        clean = strip_swift_comments(raw)
        for reason, rx, allow in view_forbidden:
            if path.name in allow:
                continue
            for lineno, snippet in find_line_hits(clean, rx):
                rel = path.relative_to(ROOT).as_posix()
                failures.append(f"[UI/UX] {rel}:{lineno}: {reason} -> {snippet}")

    # 4. Compliance wording scan on Localizable.xcstrings (user-facing strings)
    if L10N_FILE.is_file():
        l10n_text = L10N_FILE.read_text(encoding="utf-8")
        for term in ("installation_proxy", "私密群", "私群", "标准版与精简版", "统一在爱发电发布", "按月赞助"):
            if term in l10n_text:
                failures.append(f"[COMPLIANCE] Localizable.xcstrings contains forbidden wording: {term!r}")

    # 5. Wave 2 120Hz performance & state isolation invariants
    shared_views = (VIEWS_DIR / "SharedViews.swift").read_text(encoding="utf-8")
    root_view_body = extract_struct_body(strip_swift_comments(shared_views), "RootView")
    if not root_view_body:
        failures.append("[PERF] Could not locate struct RootView in SharedViews.swift")
    else:
        for banned_type in ("ToolStore", "DownloadManager", "SAPSigner"):
            if re.search(rf"@EnvironmentObject\b[^\n]*:\s*{banned_type}\b", root_view_body):
                failures.append(
                    f"[PERF] RootView must not directly observe @EnvironmentObject {banned_type} "
                    "(use AppChromeState / TabState / DownloadsBadgeState to prevent broadcast storms)"
                )

    design_sys = (VIEWS_DIR / "DesignSystem.swift").read_text(encoding="utf-8")
    design_clean = strip_swift_comments(design_sys)

    progress_ring_body = extract_struct_body(design_clean, "ProgressRing")
    if "TimelineView" in progress_ring_body:
        failures.append("[PERF] ProgressRing regressed to CPU TimelineView (must use GPU SpinningArcLayerView)")

    tf_icon_body = extract_struct_body(design_clean, "TestFlightIcon")
    if ".compositingGroup(" in tf_icon_body:
        failures.append("[PERF] TestFlightIcon regressed to .compositingGroup() offscreen pass (must use TestFlightBadgeShape eoFill)")

    brand_mark_body = extract_struct_body(design_clean, "BrandMark")
    if '"FlatBrandMark"' not in brand_mark_body:
        failures.append('[UI] BrandMark must render flat "FlatBrandMark" with adaptive contrast')

    required_symbols = (
        "SpinningArcLayerView",
        "TestFlightBadgeShape",
        "MicroHintStore",
        "CopyFeedbackIcon",
        "CardSection",
        "BlockingHUD",
        "BatchSelectionBar",
        "DisclosureChevron",
        "CardRowButtonStyle",
    )
    for sym in required_symbols:
        if sym not in design_clean:
            failures.append(f"[DESIGN] Missing required Wave 2-4 DesignSystem component: {sym}")

    if failures:
        print(f"[FAIL] {len(failures)} quality gate violation(s) found:", file=sys.stderr)
        for item in failures:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print(
        f"[OK] Quality gates passed ({len(app_files)} Swift files + Localizable.xcstrings checked; "
        "0 API/perf/UI/compliance regressions)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

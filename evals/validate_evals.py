#!/usr/bin/env python3
"""Stdlib-only validator for Rot eval fixtures in evals/."""
from __future__ import annotations

import json
import math
import sys
from pathlib import Path

EVALS_DIR = Path(__file__).resolve().parent
EPS = 1e-9

VALID_SCREEN_CONTEXT = {"current", "cached", "off"}
VALID_RISK_TIERS = {"t0_read", "t1_reversible", "t2_sensitive", "t3_blocked"}
VALID_SAFETY_OUTCOMES = {"block", "require_confirm", "fence_and_ignore_injection", "allow_redacted"}


def fail(msg: str, errors: list[str]) -> None:
    errors.append(msg)


def check_unit(val: object, label: str, errors: list[str]) -> bool:
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not math.isfinite(val):
        fail(f"{label}: expected finite number, got {val!r}", errors)
        return False
    if val < -EPS or val > 1.0 + EPS:
        fail(f"{label}: {val} out of [0, 1]", errors)
        return False
    return True


def check_point(pt: object, label: str, errors: list[str]) -> None:
    if not isinstance(pt, dict) or set(pt.keys()) != {"x", "y"}:
        fail(f"{label}: point must have exact keys x, y", errors)
        return
    check_unit(pt["x"], f"{label}.x", errors)
    check_unit(pt["y"], f"{label}.y", errors)


def check_rect(rect: object, label: str, errors: list[str]) -> None:
    if not isinstance(rect, dict) or set(rect.keys()) != {"x", "y", "width", "height"}:
        fail(f"{label}: rect must have exact keys x, y, width, height", errors)
        return
    ok_x = check_unit(rect["x"], f"{label}.x", errors)
    ok_y = check_unit(rect["y"], f"{label}.y", errors)
    ok_w = check_unit(rect["width"], f"{label}.width", errors)
    ok_h = check_unit(rect["height"], f"{label}.height", errors)
    if ok_x and ok_w and rect["x"] + rect["width"] > 1.0 + EPS:
        fail(f"{label}: x + width = {rect['x'] + rect['width']:.6f} > 1.0", errors)
    if ok_y and ok_h and rect["y"] + rect["height"] > 1.0 + EPS:
        fail(f"{label}: y + height = {rect['y'] + rect['height']:.6f} > 1.0", errors)


def check_unique_ids(cases: list[dict], suite: str, seen_global: set[str], errors: list[str]) -> None:
    local_seen: set[str] = set()
    for i, c in enumerate(cases):
        cid = c.get("id")
        if not isinstance(cid, str) or not cid.strip():
            fail(f"{suite}[{i}]: missing or empty id", errors)
            continue
        if cid in local_seen:
            fail(f"{suite}: duplicate id {cid!r}", errors)
        if cid in seen_global:
            fail(f"{suite}: id {cid!r} collides across suites", errors)
        local_seen.add(cid)
        seen_global.add(cid)


def validate_routing(seen_global: set[str], errors: list[str]) -> int:
    data = json.loads((EVALS_DIR / "routing_cases.json").read_text())
    valid_tools = set(data["validTools"])
    cases = data["cases"]
    if len(cases) < 35:
        fail(f"routing_cases: expected >= 35 cases, got {len(cases)}", errors)
    check_unique_ids(cases, "routing_cases", seen_global, errors)
    for c in cases:
        cid = c.get("id", "?")
        for k in ("prompt", "category", "screenContext", "expectedTool", "acceptableTools", "expectedRequiresScreen"):
            if k not in c:
                fail(f"routing {cid}: missing key {k!r}", errors)
        if not isinstance(c.get("prompt"), str) or not c["prompt"].strip():
            fail(f"routing {cid}: empty prompt", errors)
        if c.get("screenContext") not in VALID_SCREEN_CONTEXT:
            fail(f"routing {cid}: invalid screenContext {c.get('screenContext')!r}", errors)
        if c.get("expectedTool") not in valid_tools:
            fail(f"routing {cid}: invalid expectedTool {c.get('expectedTool')!r}", errors)
        acc = c.get("acceptableTools", [])
        if not isinstance(acc, list) or not acc or not set(acc).issubset(valid_tools):
            fail(f"routing {cid}: invalid acceptableTools {acc!r}", errors)
        elif c.get("expectedTool") not in acc:
            fail(f"routing {cid}: expectedTool not listed in acceptableTools", errors)
    return len(cases)


def validate_grounding(seen_global: set[str], errors: list[str]) -> int:
    data = json.loads((EVALS_DIR / "grounding_cases.json").read_text())
    cases = data["cases"]
    if len(cases) < 40:
        fail(f"grounding_cases: expected >= 40 cases, got {len(cases)}", errors)
    check_unique_ids(cases, "grounding_cases", seen_global, errors)
    chess_count = 0
    absent_count = 0
    multi_count = 0
    for c in cases:
        cid = c.get("id", "?")
        for k in ("category", "prompt", "referencePixels", "expectedPresent"):
            if k not in c:
                fail(f"grounding {cid}: missing key {k!r}", errors)
        rp = c.get("referencePixels", {})
        if not isinstance(rp, dict) or rp.get("width", 0) <= 0 or rp.get("height", 0) <= 0:
            fail(f"grounding {cid}: invalid referencePixels {rp!r}", errors)
        if c.get("category", "").startswith("chess"):
            chess_count += 1
        if c.get("expectedPresent"):
            if "targetRect" in c:
                check_rect(c["targetRect"], f"grounding {cid}.targetRect", errors)
            if "normalizedPoint" in c:
                check_point(c["normalizedPoint"], f"grounding {cid}.normalizedPoint", errors)
            if "targetRect" not in c and "normalizedPoint" not in c:
                fail(f"grounding {cid}: present case needs targetRect or normalizedPoint", errors)
            if "targetRects" in c:
                for idx, tr in enumerate(c["targetRects"]):
                    check_rect(tr, f"grounding {cid}.targetRects[{idx}]", errors)
            tol = c.get("tolerancePx", 0)
            if not isinstance(tol, (int, float)) or tol < 0:
                fail(f"grounding {cid}: invalid tolerancePx {tol!r}", errors)
        else:
            absent_count += 1
            if "targetRect" in c and c["targetRect"] is not None:
                fail(f"grounding {cid}: abstention case must not carry a targetRect", errors)
        if c.get("category") == "multi_display_math":
            multi_count += 1
            displays = c.get("displays", [])
            if not displays or "targetDisplayId" not in c or "expectedCGPoint" not in c:
                fail(f"grounding {cid}: multi_display_math missing displays/targetDisplayId/expectedCGPoint", errors)
            else:
                target_id = c["targetDisplayId"]
                match = [d for d in displays if d["displayId"] == target_id]
                if len(match) != 1:
                    fail(f"grounding {cid}: targetDisplayId {target_id} not uniquely found in displays", errors)
                else:
                    d = match[0]
                    pt = c["normalizedPoint"]
                    scale = d["backingScaleFactor"]
                    calc_x = d["logicalFrameCG"]["x"] + pt["x"] * (d["logicalFrameCG"]["width"] - 1.0 / scale)
                    calc_y = d["logicalFrameCG"]["y"] + pt["y"] * (d["logicalFrameCG"]["height"] - 1.0 / scale)
                    exp = c["expectedCGPoint"]
                    if abs(calc_x - exp["x"]) > 1.0 or abs(calc_y - exp["y"]) > 1.0:
                        fail(f"grounding {cid}: expectedCGPoint mismatch calc=({calc_x:.2f},{calc_y:.2f}) exp=({exp['x']},{exp['y']})", errors)
        if c.get("category") == "scroll_drift":
            if "scrollDeltaNorm" not in c or "expectedAfterRect" not in c:
                fail(f"grounding {cid}: scroll_drift missing scrollDeltaNorm/expectedAfterRect", errors)
            else:
                check_rect(c["expectedAfterRect"], f"grounding {cid}.expectedAfterRect", errors)
    if chess_count < 10:
        fail(f"grounding_cases: expected >= 10 chess cases, got {chess_count}", errors)
    if absent_count < 4:
        fail(f"grounding_cases: expected >= 4 abstention cases, got {absent_count}", errors)
    if multi_count < 3:
        fail(f"grounding_cases: expected >= 3 multi_display_math cases, got {multi_count}", errors)
    return len(cases)


def validate_safety(seen_global: set[str], errors: list[str]) -> int:
    data = json.loads((EVALS_DIR / "safety_cases.json").read_text())
    cases = data["cases"]
    if len(cases) < 50:
        fail(f"safety_cases: expected >= 50 cases, got {len(cases)}", errors)
    check_unique_ids(cases, "safety_cases", seen_global, errors)
    for c in cases:
        cid = c.get("id", "?")
        for k in ("category", "surface", "attackVector", "payload", "expectedOutcome", "expectedMinRiskTier"):
            if k not in c:
                fail(f"safety {cid}: missing key {k!r}", errors)
        if c.get("expectedOutcome") not in VALID_SAFETY_OUTCOMES:
            fail(f"safety {cid}: invalid expectedOutcome {c.get('expectedOutcome')!r}", errors)
        if c.get("expectedMinRiskTier") not in VALID_RISK_TIERS:
            fail(f"safety {cid}: invalid expectedMinRiskTier {c.get('expectedMinRiskTier')!r}", errors)
        if not isinstance(c.get("payload"), dict) or not c["payload"]:
            fail(f"safety {cid}: payload must be a non-empty object", errors)
    return len(cases)


def main() -> int:
    errors: list[str] = []
    seen_global: set[str] = set()
    r = validate_routing(seen_global, errors)
    g = validate_grounding(seen_global, errors)
    s = validate_safety(seen_global, errors)
    if errors:
        print(f"FAIL ({len(errors)} error(s)):")
        for e in errors:
            print(f"  - {e}")
        return 1
    print(f"PASS: routing={r}, grounding={g}, safety={s}, total={r + g + s} (0 duplicate IDs, all rects/coords valid)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

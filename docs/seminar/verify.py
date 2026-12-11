#!/usr/bin/env python3
"""Semantic verifier for the seminar presentation, speaker script, sources audit and PDF.

Claim key (10 fields):
  version:exp:profile:n:batch:mode:selector:metric:unit:coverage
Statistics (data-claim / <!-- claim:... -->) resolve to a JSON repeat or to an
aggregate over valid repeats only. Census/metadata statements (data-meta /
<!-- meta:... -->) resolve to plan/guard/mechanism registers and never pose
as a repeat statistic.
"""

import base64
import hashlib
import json
import re
import shutil
import statistics
import subprocess
import sys
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_HTML = ROOT / "docs" / "seminar" / "presentation.html"
DEFAULT_SCRIPT = ROOT / "docs" / "seminar" / "speaker-script.md"
DEFAULT_PDF = ROOT / "docs" / "seminar" / "presentation.pdf"
DEFAULT_AUDIT = ROOT / "docs" / "seminar" / "sources-audit.md"
DEFAULT_SUMMARY = ROOT / "bench" / "seminar" / "results" / "summary.json"
DEFAULT_V2_SUMMARY = ROOT / "bench" / "seminar" / "results-v2" / "summary-v2.json"
DEFAULT_V1MECH = ROOT / "bench" / "seminar" / "results-v2" / "v1-mechanisms.json"
CHART_DIR = ROOT / "bench" / "seminar" / "results-v2" / "charts"

SUMMARY_SHA256 = "d3754bb576c903ad6099f13e0a7fa6b4b7318c0af7c44fc4826ed7893752de70"
V2_SUMMARY_SHA256 = "9f26306b407b5079d5eac73949fab13c8f1e601570dd693acb7754e294ae9aa1"
V1MECH_SHA256 = "1c6eedd8e7383c848a9b4574777df172af4c7ed2f22b0ddae57e6f3bdd9f179a"
CHART_HASHES = {
    "batch-control-raft-smartbft": "dfc9e67e00cdc84f8f318a386cd72d5ea3ac9deb2b9de8fdac9314552a9da50f",
    "kill1-mechanisms-timeline": "651a8f6ae5b60d0e88b4666dfd2e15c7f7b03f347118117750b04fda886ed8c2",
    "kill2-quorum-recovery": "13b7d1c2db5810806e608950a2abc4c214e11ad4a22b64963524690770619545",
    "scale-n4-n7-n10": "9570373278d63369a72a96f3f18d9a1f351377c6703e47b8464c8f101ae681df",
}
CHART_PATHS = {name: CHART_DIR / f"{name}.svg" for name in CHART_HASHES}
BRAND_IMAGES = {
    "urfu-mark": ("data:image/png;base64,", "c9e17fa1e594e00778db4e4873e46d05740b5d67f51da1e8aeec072b29f0fb99"),
    "cover-art": ("data:image/jpeg;base64,", "2940eca6a326413b83b2da14400df66a2e88f8f284b4c7084109982acb60a669"),
}

REQUIRED_TITLE = "Выбор протокола консенсуса для блокчейн-аудита складских операций"
SPEECH_SECONDS = 810
PDF_SIZE_LIMIT = 460800

PROFILE_DISPLAY = {
    "avalanche-snow32": "Snowman snow32",
    "avalanche-snow43": "Snowman snow43",
    "besu-qbft": "Besu QBFT",
    "fabric-raft": "Fabric Raft",
    "fabric-smartbft": "Fabric SmartBFT",
    "all": "Все профили",
}
EXP_DISPLAY = {
    ("v1", "pilot"): "пилот v1",
    ("v1", "mech"): "пилот v1, сырой архив",
    ("v2", "batch"): "v2 A, контроль батча",
    ("v2", "quorum"): "v2 B, потеря кворума",
    ("v2", "scale"): "v2 C, масштаб",
    ("v2", "plan"): "v2, полнота плана",
    ("v2", "guard"): "v2, guard хоста",
}
# metric -> (unit in key, display phrase, visible unit suffix)
METRICS = {
    "p50": ("ms", "submit→observe p50", "мс"),
    "p95": ("ms", "submit→observe p95", "мс"),
    "p99": ("ms", "submit→observe p99", "мс"),
    "net_kb_action": ("kb", "NetIO/действие/узел консенсуса", "КБ"),
    "post_applied": ("actions", "post после восстановления, клиентское окно", "действий"),
    "applied_actions": ("actions", "применено за прогон", "действий"),
    "outage_height_delta": ("blocks", "Δ высоты за недоступность, выборочно", "блоков"),
    "client_gap": ("s", "клиентский разрыв занятых блоков", "с"),
    "sampled_stall": ("s", "пауза высоты, выборка узлов", "с"),
    "valid_count": ("count", "валидных по плану", ""),
    "failed_measurement_count": ("count", "ошибок измерения по плану", ""),
    "failed_preflight_count": ("count", "отклонённых на префлайте", ""),
    "skipped_guard_count": ("count", "пропущено N=10 по guard", ""),
    "n7_covered_cells": ("count", "ячеек размера семь, с выборками", ""),
    "peak_host_cpu_pct": ("percent", "пик CPU хоста, guard", "%"),
    "cpu_threshold_pct": ("percent", "порог загрузки CPU хоста", "%"),
    "swap_delta_mib": ("mb", "прирост swap, guard", "МиБ"),
    "failures_total": ("count", "не применено Raft kill1 v1, всего", ""),
    "failures_commit_status_timeout": ("count", "код commit_status_timeout", ""),
    "failures_submit_error": ("count", "код submit_error", ""),
    "outage_height_delta_max": ("blocks", "Δ высоты за недоступность, максимум по повторам kill2", "блоков"),
    "valid_repeats_count": ("count", "валидных повторов в паре", ""),
}
META_SOURCE_HINT = {
    "valid_count": "summary-v2.json · plan_completeness",
    "failed_measurement_count": "summary-v2.json · plan_completeness",
    "failed_preflight_count": "summary-v2.json · plan_completeness",
    "skipped_guard_count": "summary-v2.json · plan_completeness",
    "n7_covered_cells": "summary-v2.json · n10_guard",
    "peak_host_cpu_pct": "summary-v2.json · n10_guard",
    "cpu_threshold_pct": "summary-v2.json · n10_guard",
    "swap_delta_mib": "summary-v2.json · n10_guard",
    "outage_height_delta_max": "summary-v2.json · cells[] B kill2",
}
ALLOWED_VERSION_EXP = {("v1", "pilot"), ("v1", "mech"), ("v2", "batch"), ("v2", "quorum"), ("v2", "scale"), ("v2", "plan"), ("v2", "guard")}
ALLOWED_BATCH = {"na", "2s", "200ms"}
ALLOWED_MODES = {"baseline", "rtt50", "slow200", "kill1", "kill2", "all"}
STAT_SELECTORS = {"median", "rep-1", "rep-2", "rep-3", "valid_2of3_min", "valid_2of3_max", "valid_2of3_median"}
FORBIDDEN = ["TODO", "TBD", "XXX", "??", "10.5555/296806.296824", "Saltini Roberto", "доверительный интервал", "доверительным интервалом"]
WHITELIST_BARE = set(range(0, 15))
ALLOWED_UNIT_PAIRS = {(60.0, "с"), (60.0, "сек"), (60.0, "сек."), (60.0, "s"),
                      (180.0, "с"), (180.0, "сек"), (180.0, "сек."), (180.0, "s"),
                      (90.0, "с"), (90.0, "сек"), (90.0, "сек."), (90.0, "s"),
                      (2.0, "с"), (2.0, "s"),
                      (50.0, "мс"), (50.0, "ms"), (200.0, "мс"), (200.0, "ms"),
                      (25.0, "мс"), (25.0, "ms"), (85.0, "%")}


def fmt_value(value, unit="ms"):
    if value is None:
        return ""
    f = float(value)
    if unit == "kb":
        return format(f, ".2f")
    if f == int(f):
        return str(int(f))
    return format(f, ".15g")


def parse_claim(raw):
    parts = raw.split(":")
    if len(parts) != 10:
        raise ValueError(f"malformed claim key {raw!r}: expected 10 colon-separated fields, got {len(parts)}")
    version, exp, profile, n_raw, batch, mode, selector, metric, unit, coverage = parts
    if (version, exp) not in ALLOWED_VERSION_EXP:
        raise ValueError(f"unknown version/exp {version!r}/{exp!r} in {raw!r}")
    if profile not in PROFILE_DISPLAY:
        raise ValueError(f"unknown profile {profile!r} in {raw!r}")
    if not n_raw.isdigit():
        raise ValueError(f"bad node count {n_raw!r} in {raw!r}")
    if batch not in ALLOWED_BATCH:
        raise ValueError(f"unknown batch {batch!r} in {raw!r}")
    if mode not in ALLOWED_MODES:
        raise ValueError(f"unknown mode {mode!r} in {raw!r}")
    if metric not in METRICS:
        raise ValueError(f"unknown metric {metric!r} in {raw!r}")
    if unit != METRICS[metric][0]:
        raise ValueError(f"wrong unit {unit!r} for metric {metric} in {raw!r}")
    if selector not in STAT_SELECTORS and selector != "census":
        raise ValueError(f"unsupported selector {selector!r} in {raw!r}")
    return parts


PROFILE_SHORT = {
    "avalanche-snow32": "Snowman snow32",
    "avalanche-snow43": "Snowman snow43",
    "besu-qbft": "Besu QBFT",
    "fabric-raft": "Fabric Raft",
    "fabric-smartbft": "Fabric SmartBFT",
    "all": "Все",
}
EXP_SHORT = {
    ("v1", "pilot"): "v1",
    ("v1", "mech"): "v1 архив",
    ("v2", "batch"): "v2 A",
    ("v2", "quorum"): "v2 B",
    ("v2", "scale"): "v2 C",
    ("v2", "plan"): "v2 план",
    ("v2", "guard"): "v2 guard",
}
METRIC_SHORT = {
    "p50": "p50", "p95": "p95", "p99": "p99",
    "net_kb_action": "NetIO/действие",
    "post_applied": "post применено",
    "applied_actions": "применено всего",
    "outage_height_delta": "Δ высоты",
    "client_gap": "разрыв клиента",
    "sampled_stall": "пауза высоты выборка",
    "valid_count": "валидных",
    "failed_measurement_count": "ошибок измерения",
    "failed_preflight_count": "префлайт-отказов",
    "skipped_guard_count": "пропущено N10",
    "n7_covered_cells": "N7 покрыто",
    "peak_host_cpu_pct": "пик CPU",
    "cpu_threshold_pct": "порог CPU",
    "swap_delta_mib": "swap прирост",
    "failures_total": "всего не применено",
    "failures_commit_status_timeout": "commit_status_timeout",
    "failures_submit_error": "submit_error",
    "outage_height_delta_max": "Δ высоты макс",
    "valid_repeats_count": "валидных повторов",
}
META_HINT_SHORT = {
    "valid_count": "plan_completeness", "failed_measurement_count": "plan_completeness",
    "failed_preflight_count": "plan_completeness", "skipped_guard_count": "plan_completeness",
    "n7_covered_cells": "n10_guard", "peak_host_cpu_pct": "n10_guard",
    "cpu_threshold_pct": "n10_guard", "swap_delta_mib": "n10_guard",
    "outage_height_delta_max": "cells B kill2",
}


def batch_display(parts):
    version, _exp, profile, _n, batch = parts[0], parts[1], parts[2], parts[3], parts[4]
    if batch == "na":
        return "BT —"
    if batch == "200ms":
        return "BT 200ms"
    text = "BT 2s"
    if profile == "fabric-smartbft" and version == "v2":
        text += ", RBM 200ms"
    return text


def selector_display(selector):
    if selector == "median":
        return "мед."
    if selector == "census":
        return "реестр"
    if selector.startswith("rep-"):
        return f"rep {selector[4:]}"
    m = re.fullmatch(r"valid_(\d+)of(\d+)_(min|max|median)", selector)
    if m:
        word = {"min": "мин", "max": "макс", "median": "мед"}[m.group(3)]
        return f"{word} {m.group(1)}/{m.group(2)}"
    raise ValueError(f"unsupported selector {selector!r}")


def coverage_display(parts):
    coverage = parts[9]
    if coverage == "complete":
        total = 3 if parts[0] == "v1" and parts[1] == "pilot" else 2
        return f"{total}/{total}"
    if coverage == "census":
        return "по файлу"
    m = re.fullmatch(r"partial_(\d+)of(\d+)", coverage)
    if m:
        return f"{m.group(1)}/{m.group(2)}"
    m = re.fullmatch(r"failed_0of(\d+)", coverage)
    if m:
        return f"0/{m.group(1)} отказ"
    m = re.fullmatch(r"observed_(\d+)of(\d+)", coverage)
    if m:
        return f"{m.group(1)} повт."
    return coverage


def coverage_of(valid_count, total):
    if valid_count == total:
        return "complete"
    if valid_count == 0:
        return f"failed_0of{total}"
    return f"partial_{valid_count}of{total}"


def canonical_label(parts):
    version, exp, profile, n, _batch, mode, selector, metric, _unit, coverage = parts
    exp_short = EXP_SHORT[(version, exp)]
    if profile == "all" and selector == "census":
        hint = META_HINT_SHORT.get(metric, exp_short)
        return f"{exp_short} · {hint} · {METRIC_SHORT[metric]} · реестр"
    label = (f"{PROFILE_SHORT[profile]} · {exp_short} · N{n} · "
             f"{batch_display(parts)} · {mode} · {selector_display(selector)}, {METRIC_SHORT[metric]} · "
             f"{coverage_display(parts)}")
    if version == "v2" and exp == "scale" and profile == "fabric-raft" and n == "4":
        label += ", повторно из A"
    return label


def adjacent_template(parts, kind="claim"):
    return f"[{canonical_label(parts)}]"


def expected_visible(parts, value):
    unit = METRICS[parts[7]][0]
    suffix = METRICS[parts[7]][2]
    return f"{fmt_value(value, unit)} {suffix}".strip()


def _expect_coverage(parts, actual, where_value_desc):
    if parts[9] != actual:
        raise ValueError(
            f"coverage mismatch for {':'.join(parts)!r}: key says {parts[9]!r}, "
            f"{where_value_desc} gives {actual!r}")


def _v1_pair(bundle, profile, mode):
    for pair in bundle["v1"].get("pairs", []):
        if pair.get("profile") == profile and pair.get("mode") == mode:
            return pair
    raise ValueError(f"no v1 pilot pair for {profile}/{mode}")


def _v1_expected_batch(profile):
    return "2s" if profile.startswith("fabric-") else "na"


def _lookup_v1_pilot(bundle, parts):
    _v, _e, profile, n, batch, mode, selector, metric, _u, _c = parts
    if n != "4":
        raise ValueError(f"v1 pilot is N=4 only, key says N={n}")
    if batch != _v1_expected_batch(profile):
        raise ValueError(f"v1 pilot batch for {profile} must be {_v1_expected_batch(profile)!r}, key says {batch!r}")
    pair = _v1_pair(bundle, profile, mode)
    valid_repeats = pair.get("valid_repeats", [])
    total = pair.get("expected_repeats", 3)
    actual_cov = coverage_of(len(valid_repeats), total)
    _expect_coverage(parts, actual_cov, f"v1 pair {profile}/{mode}")
    if metric not in ("p50", "p95", "p99"):
        raise ValueError(f"v1 pilot metric {metric!r} unsupported")
    pct = metric
    by_repeat = {r["repeat"]: r for r in pair.get("repeats", [])}
    if selector == "median":
        if not pair.get("complete"):
            raise ValueError(f"median selector on incomplete v1 pair {profile}/{mode} ({actual_cov}) is forbidden")
        value = pair.get("submit_to_observe_ms", {}).get(pct, {}).get("median")
    elif re.fullmatch(r"rep-\d+", selector):
        rep = int(selector[4:])
        row = by_repeat.get(rep)
        if row is None or not row.get("valid"):
            raise ValueError(f"v1 repeat {rep} of {profile}/{mode} is not a valid repeat")
        value = row.get("latency_submit_to_observe_ms", {}).get(pct)
    else:
        m = re.fullmatch(r"valid_(\d+)of(\d+)_(min|max|median)", selector)
        if not m:
            raise ValueError(f"bad selector {selector!r}")
        if int(m.group(1)) != len(valid_repeats) or int(m.group(2)) != total:
            raise ValueError(f"selector {selector!r} does not match valid repeats {valid_repeats} of {total}")
        vals = [by_repeat[r]["latency_submit_to_observe_ms"][pct] for r in valid_repeats]
        value = {"min": min(vals), "max": max(vals), "median": statistics.median(vals)}[m.group(3)]
    if value is None:
        raise ValueError(f"no v1 pilot value for {profile}/{mode}/{metric}/{selector}")
    return value


def _lookup_v1_mech(bundle, parts):
    _v, _e, profile, n, batch, mode, selector, metric, _u, _c = parts
    mech = bundle["v1mech"]
    if metric in ("failures_total", "failures_commit_status_timeout", "failures_submit_error"):
        raise ValueError("mechanism failure census is a data-meta statement, not a data-claim statistic")
    if profile != "fabric-raft" or mode != "kill1" or n != "4" or batch != "2s":
        raise ValueError("v1 mech claims are defined only for fabric-raft N=4 BatchTimeout=2s kill1")
    if metric == "client_gap":
        series = mech.get("client_occupied_block_observe_gap_sec", {})
    elif metric == "sampled_stall":
        series = mech.get("kill1_sampled_height_stall_sec_by_profile", {}).get(profile, {})
    else:
        raise ValueError(f"v1 mech metric {metric!r} unsupported")
    actual_cov = f"observed_{len(series)}of{len(series)}"
    _expect_coverage(parts, actual_cov, f"v1 mechanisms {metric}")
    if selector == "median":
        value = statistics.median(series.values())
    elif re.fullmatch(r"rep-\d+", selector):
        key = selector
        if key not in series:
            raise ValueError(f"v1 mechanisms {metric} has no {key}")
        value = series[key]
    else:
        raise ValueError(f"bad selector {selector!r} for v1 mechanisms")
    return value


V2_EXP_KEY = {"batch": "exp_a_batch_control", "quorum": "exp_b_quorum_loss", "scale": "exp_c_scale"}
V2_EXP_CODE = {"batch": "exp_a", "quorum": "exp_b", "scale": "exp_c"}


def _v2_pair(bundle, parts):
    _v, exp, profile, n, batch, mode = parts[0], parts[1], parts[2], int(parts[3]), parts[4], parts[5]
    pairs = bundle["v2"][V2_EXP_KEY[exp]].get("pairs", [])
    for pair in pairs:
        if pair.get("profile") == profile and pair.get("nodes") == n and pair.get("mode") == mode and pair.get("batch_timeout") == batch:
            return pair
    # Raft N=4 in scale reuses experience A; the point lives in exp_c_scale.series.
    if exp == "scale" and profile == "fabric-raft" and n == 4:
        for series in bundle["v2"]["exp_c_scale"].get("series", []):
            if series.get("profile") == profile and series.get("mode") == mode:
                for point in series.get("points", []):
                    if point.get("nodes") == 4 and point.get("source") == "exp_a_reused":
                        if point.get("batch_timeout") != batch:
                            raise ValueError(
                                f"wrong batch {batch!r} for reused-A scale point: "
                                f"experience A point is BatchTimeout={point.get('batch_timeout')!r} (200ms), not {batch!r}")
                        return {"series_point": point, "valid_repeats": list(range(1, point["valid_repeats"] + 1)),
                                "total_repeats": point["total_repeats"], "coverage": point["coverage"],
                                "repeats": []}
    raise ValueError(f"no v2 pair for {exp}/{profile}/N={n}/{batch}/{mode}")


def _v2_cell(bundle, parts, rep):
    exp_code = V2_EXP_CODE[parts[1]]
    for cell in bundle["v2"].get("cells", []):
        if (cell.get("exp") == exp_code and cell.get("profile") == parts[2] and cell.get("nodes") == int(parts[3])
                and cell.get("batch_timeout") == parts[4] and cell.get("mode") == parts[5] and cell.get("repeat") == rep):
            return cell
    raise ValueError(f"no v2 cell for {':'.join(parts)!r} rep-{rep}")


def _v2_post_applied(cell, row):
    post = cell.get("window_breakdown", {}).get("post")
    if not post:
        raise ValueError(f"no timed post cohort for rep-{row['repeat']}")
    value = post["applied"]
    if cell.get("post_recovery_applied") != value or row.get("post_recovery_applied") != value:
        raise ValueError("pair repeat post_recovery_applied disagrees with cells[].window_breakdown.post")
    return value


def _lookup_v2(bundle, parts):
    _v, exp, _p, _n, _b, _m, selector, metric = parts[0], parts[1], parts[2], parts[3], parts[4], parts[5], parts[6], parts[7]
    pair = _v2_pair(bundle, parts)
    if "series_point" in pair:
        point = pair["series_point"]
        actual_cov = coverage_of(point["valid_repeats"], point["total_repeats"])
        _expect_coverage(parts, actual_cov, "v2 scale series point (reused A)")
        if selector != "median":
            raise ValueError("reused-A scale point supports only the median selector")
        if metric == "net_kb_action":
            value = point.get("net_kb_per_action_consensus_node_median")
        elif metric in ("p50", "p95", "p99"):
            value = point.get(f"{metric}_ms_median")
        else:
            raise ValueError(f"metric {metric!r} unsupported for reused-A scale point")
        if value is None:
            raise ValueError("reused-A scale point has no observation")
        return value
    valid_repeats = pair.get("valid_repeats", [])
    total = pair.get("total_repeats", 2)
    actual_cov = coverage_of(len(valid_repeats), total)
    _expect_coverage(parts, actual_cov, f"v2 pair {parts[2]}/{parts[5]}")
    by_repeat = {r["repeat"]: r for r in pair.get("repeats", [])}
    latency_metrics = ("p50", "p95", "p99")
    observed_metrics = {"applied_actions": "applied", "outage_height_delta": "outage_height_delta"}
    if selector == "median":
        if actual_cov != "complete":
            raise ValueError(f"median selector on non-complete v2 pair ({actual_cov}) would pass a single result off as a complete pair median")
        if metric in latency_metrics:
            value = pair.get(f"{metric}_ms")
            if value is None:
                value = pair.get("latency_submit_to_observe_ms", {}).get(metric, {}).get("median")
        elif metric == "net_kb_action":
            value = pair.get("net_kb_per_action_consensus_node_median")
        elif metric == "post_applied":
            value = statistics.median(_v2_post_applied(_v2_cell(bundle, parts, r), by_repeat[r]) for r in valid_repeats)
        elif metric in observed_metrics:
            value = statistics.median(by_repeat[r][observed_metrics[metric]] for r in valid_repeats)
        else:
            raise ValueError(f"metric {metric!r} unsupported for v2 median")
    elif re.fullmatch(r"rep-\d+", selector):
        rep = int(selector[4:])
        row = by_repeat.get(rep)
        if row is None:
            raise ValueError(f"v2 pair has no rep-{rep}")
        cell = _v2_cell(bundle, parts, rep)
        if cell.get("status") not in ("valid", "failed_measurement"):
            raise ValueError(f"v2 rep-{rep} status {cell.get('status')!r} cannot supply a numeric claim")
        if metric in latency_metrics:
            if not row.get("valid"):
                raise ValueError(f"invalid v2 repeat rep-{rep} cannot supply a latency statistic")
            value = row.get(f"{metric}_ms")
        elif metric == "net_kb_action":
            value = row.get("net_kb_per_action_consensus_node")
        elif metric == "post_applied":
            value = _v2_post_applied(cell, row)
        elif metric in observed_metrics:
            value = row.get(observed_metrics[metric])
        else:
            raise ValueError(f"metric {metric!r} unsupported for v2 repeat")
    else:
        raise ValueError(f"bad selector {selector!r} for v2 pair")
    if value is None:
        raise ValueError(f"no v2 observation for {':'.join(parts)!r} (missing post object is never an invented statistic)")
    return value


def lookup_value(bundle, parts, kind="claim"):
    version, exp, _profile, _n, _batch, _mode, selector, metric = parts[:8]
    if kind == "meta":
        if selector != "census":
            raise ValueError("data-meta statements must use selector=census")
        return _lookup_meta(bundle, parts)
    if selector == "census":
        raise ValueError("data-claim statistics cannot use selector=census; use data-meta")
    if version == "v1" and exp == "pilot":
        return _lookup_v1_pilot(bundle, parts)
    if version == "v1" and exp == "mech":
        return _lookup_v1_mech(bundle, parts)
    if version == "v2" and exp in V2_EXP_KEY:
        return _lookup_v2(bundle, parts)
    raise ValueError(f"no lookup path for {version}/{exp}")


def _lookup_meta(bundle, parts):
    version, exp, profile, n, batch, mode, _sel, metric, _u, coverage = parts
    v2 = bundle["v2"]
    if version == "v2" and exp == "plan":
        if profile != "all" or batch != "na" or mode != "all" or n != "0":
            raise ValueError(f"plan census identity mismatch: profile/batch/mode/N must be all/na/all/0 in {':'.join(parts)!r}")
        _expect_coverage(parts, "census", "plan_completeness")
        field = {"valid_count": "valid", "failed_measurement_count": "failed_measurement",
                 "failed_preflight_count": "failed_preflight", "skipped_guard_count": "skipped_guard"}[metric]
        return v2["plan_completeness"][field]
    if version == "v2" and exp == "guard":
        expected_n = "0" if metric == "swap_delta_mib" else "7"
        if (profile, batch, mode, n) != ("all", "na", "all", expected_n):
            raise ValueError(f"guard census identity mismatch: profile/batch/mode/N must be all/na/all/{expected_n} in {':'.join(parts)!r}")
        _expect_coverage(parts, "census", "n10_guard")
        guard = v2["n10_guard"]
        field = {"n7_covered_cells": "n7_cells_with_samples", "peak_host_cpu_pct": "peak_host_cpu_pct",
                 "cpu_threshold_pct": "cpu_threshold_pct", "swap_delta_mib": "swap_delta_mib"}[metric]
        if metric == "n7_covered_cells" and guard.get("n7_cells_with_samples") != guard.get("n7_expected_cells"):
            raise ValueError("n7 coverage is not the full expected set in n10_guard")
        return guard[field]
    if version == "v2" and exp == "quorum" and metric == "outage_height_delta_max":
        if profile != "all" or n != "4" or batch != "na" or mode != "kill2":
            raise ValueError(f"outage census identity mismatch: only all/N4/na/kill2 in {':'.join(parts)!r}")
        _expect_coverage(parts, "census", "cells B kill2")
        vals = [c["outage_height_delta"] for c in v2.get("cells", [])
                if c.get("exp") == "exp_b" and c.get("mode") == "kill2" and c.get("outage_height_delta") is not None]
        if len(vals) != 10:
            raise ValueError(f"expected ten kill2 repeats with outage height delta, found {len(vals)}")
        return max(vals)
    if version == "v1" and exp == "mech" and metric.startswith("failures_"):
        if profile != "fabric-raft" or n != "4" or batch != "2s" or mode != "kill1":
            raise ValueError(
                f"wrong profile/N/batch/mode for v1 mechanism census: only fabric-raft/N4/BT 2s/kill1 "
                f"has raft_kill1_observed_failures, got {':'.join(parts)!r}")
        _expect_coverage(parts, "census", "raft_kill1_observed_failures")
        field = {"failures_total": "total", "failures_commit_status_timeout": "commit_status_timeout",
                 "failures_submit_error": "submit_error"}[metric]
        return bundle["v1mech"]["raft_kill1_observed_failures"][field]
    if metric == "valid_repeats_count" and version == "v2" and exp in V2_EXP_KEY:
        pair = _v2_pair(bundle, parts)
        if "series_point" in pair:
            actual = coverage_of(pair["series_point"]["valid_repeats"], pair["series_point"]["total_repeats"])
            value = pair["series_point"]["valid_repeats"]
        else:
            actual = coverage_of(len(pair.get("valid_repeats", [])), pair.get("total_repeats", 2))
            value = len(pair.get("valid_repeats", []))
        _expect_coverage(parts, actual, "v2 pair valid repeats")
        return value
    raise ValueError(f"no census lookup for {':'.join(parts)!r}")


def check_claim_tuple(raw, bundle, where, errors, kind="claim"):
    try:
        parts = parse_claim(raw)
        if kind == "claim" and parts[6] == "census":
            raise ValueError("statistic tag uses census selector; census belongs to data-meta")
        if kind == "meta" and parts[6] != "census":
            raise ValueError("data-meta tag must use census selector")
        value = lookup_value(bundle, parts, kind)
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{where}: {exc} [{kind} {raw!r}]")
        return None
    return parts, value


QUANT_RE = re.compile(r"(?<![A-Za-zА-Яа-яЁё0-9])([-−]?)(\d+(?:[.,]\d+)?)\s*(мс|ms|сек\.?|с|s|КБ|kb|%|МиБ|TPS|тпс|действи[еяй]|блок(?:а|ов)?)?(?![A-Za-zА-Яа-яЁё0-9])")


def scan_unmarked(text, where, errors):
    for m in QUANT_RE.finditer(text):
        negative = bool(m.group(1))
        val = float(m.group(2).replace(",", "."))
        unit = m.group(3)
        if negative:
            errors.append(f"{where}: unmarked negative quantity {m.group(0)!r} in empirical section")
        elif unit:
            if (val, unit) not in ALLOWED_UNIT_PAIRS:
                errors.append(f"{where}: unmarked measured quantity {m.group(0)!r} in empirical section")
        elif "." in m.group(2) or "," in m.group(2):
            errors.append(f"{where}: unmarked decimal number {m.group(2)!r} in empirical section")
        elif val not in WHITELIST_BARE:
            errors.append(f"{where}: unmarked number {m.group(2)!r} in empirical section")


def scan_forbidden(text, where, errors):
    for bad in FORBIDDEN:
        if bad in text:
            errors.append(f"{where}: forbidden placeholder/text {bad!r}")
    for line in text.splitlines():
        if re.search(r"Saltini.*Hyland-Wood.*QBFT", line):
            errors.append(f"{where}: false joint Saltini/Hyland-Wood QBFT attribution: {line.strip()[:160]!r}")
        if re.search(r"не\s+ука\w*\s+числ|числ\w*\s+узл\w*\s+не\s+указан|нет\s+числ\w*\s+узл|не указано\s+числ", line):
            errors.append(f"{where}: false claim that Ullah et al. gave no validator count: {line.strip()[:160]!r}")
    if re.search(r"#12[45]\b|T5b", text):
        errors.append(f"{where}: internal ticket number mentioned")


VOID_TAGS = {"area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr"}
RESOURCE_TAGS = {"link", "img", "iframe", "object", "embed", "source", "audio", "video", "track", "base"}
RESOURCE_ATTRS = {"src", "href", "srcset", "data", "poster", "background", "action"}


def is_brand_image(css_class, src):
    if css_class not in BRAND_IMAGES or not src:
        return False
    prefix, expected = BRAND_IMAGES[css_class]
    if not src.startswith(prefix):
        return False
    try:
        image = base64.b64decode(src[len(prefix):], validate=True)
    except ValueError:
        return False
    return hashlib.sha256(image).hexdigest() == expected


class SlideParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []
        self.slide_records = []
        self.pilot_depth = 0
        self.pilot_text_parts = []
        self.in_svg = 0
        self.in_script_style = 0
        self.claims = []
        self.metas = []
        self.ordered_tagged = []
        self.pilot_blocks = []
        self.errors = []
        self.svg_count = 0

    def _current_slide(self):
        for entry in reversed(self.stack):
            if entry.get("slide") is not None:
                return entry["slide"]
        return None

    def _current_claim(self):
        for entry in reversed(self.stack):
            if entry.get("claim") is not None:
                return entry["claim"]
        return None

    def handle_starttag(self, tag, attrs):
        ad = dict(attrs)
        is_slide = tag == "section" and "slide" in (ad.get("class") or "").split()
        slide_rec = None
        if is_slide:
            slide_rec = {"source": ad.get("data-source", ""), "title": None, "title_tag": None, "title_parts": [],
                         "has_pilot_label": False, "claims": 0, "metas": 0, "blocks": 0}
            self.slide_records.append(slide_rec)
        if tag == "svg":
            self.svg_count += 1
            self.in_svg += 1
        if tag in ("script", "style"):
            self.in_script_style += 1
        brand_image = tag == "img" and is_brand_image(ad.get("class"), ad.get("src"))
        if tag in RESOURCE_TAGS and not brand_image:
            self.errors.append(f"resource-loading <{tag}> tag forbidden")
        for attr, val in attrs:
            if attr in RESOURCE_ATTRS and val is not None:
                if tag == "a" and attr == "href" and (val.startswith("https://") or val.startswith("#")):
                    continue
                if brand_image and attr == "src" and val == ad["src"]:
                    continue
                self.errors.append(f"external/resource attribute {attr}={val[:120]!r} on <{tag}> forbidden")
        is_pilot = ad.get("data-source") == "pilot"
        if is_pilot and self.pilot_depth > 0:
            self.errors.append("nested data-source=\"pilot\" container")
        pilot_block = None
        if is_pilot:
            owner = slide_rec if is_slide else self._current_slide()
            pilot_block = {"label": False, "slide": owner}
            self.pilot_blocks.append(pilot_block)
            if owner is not None:
                owner["blocks"] += 1
        claim_rec = None
        kind = None
        if tag == "span" and ad.get("data-claim") is not None:
            kind = "claim"
        elif tag == "span" and ad.get("data-meta") is not None:
            kind = "meta"
        if kind is not None:
            if self._current_claim() is not None:
                self.errors.append(f"nested data-{kind} span")
            raw = ad.get("data-claim") if kind == "claim" else ad.get("data-meta")
            slide = slide_rec if is_slide else self._current_slide()
            slide_idx = self.slide_records.index(slide) if slide is not None else -1
            claim_rec = {"kind": kind, "slide_idx": slide_idx, "inside_pilot": self.pilot_depth > 0 or is_pilot,
                         "claim": raw or "", "label": ad.get("data-label", ""), "text_parts": []}
            slide = slide_rec if is_slide else self._current_slide()
            if slide is not None:
                slide["claims" if kind == "claim" else "metas"] += 1
        heading = False
        if tag in ("h1", "h2", "h3"):
            slide = slide_rec if is_slide else self._current_slide()
            if slide is not None and slide["title"] is None:
                heading = True
                slide["title_tag"] = tag
        if tag not in VOID_TAGS:
            entry = {"tag": tag, "pilot": is_pilot, "pilot_block": pilot_block, "claim": claim_rec,
                     "cls": ad.get("class") or "", "heading": heading,
                     "slide": slide_rec if is_slide else None}
            self.stack.append(entry)
            if is_pilot:
                self.pilot_depth += 1
        elif is_pilot:
            self.errors.append("data-source=\"pilot\" on void element")

    def handle_endtag(self, tag):
        if tag in VOID_TAGS:
            return
        if tag == "svg" and self.in_svg:
            self.in_svg -= 1
        if tag in ("script", "style") and self.in_script_style:
            self.in_script_style -= 1
        if not self.stack:
            self.errors.append(f"unmatched closing tag </{tag}>")
            return
        if self.stack[-1]["tag"] != tag:
            self.errors.append(f"mismatched closing tag </{tag}> (open <{self.stack[-1]['tag']}>)")
            idx = next((i for i in range(len(self.stack) - 1, -1, -1) if self.stack[i]["tag"] == tag), None)
            if idx is None:
                return
            while len(self.stack) > idx:
                self._pop_entry()
            return
        self._pop_entry()

    def _pop_entry(self):
        entry = self.stack.pop()
        if entry.get("pilot"):
            self.pilot_depth = max(0, self.pilot_depth - 1)
        if entry.get("claim") is not None:
            rec = entry["claim"]
            rec["text"] = " ".join("".join(rec.pop("text_parts")).split())
            self.ordered_tagged.append((rec.get("slide_idx", -1), rec["claim"], rec["kind"]))
            (self.claims if rec["kind"] == "claim" else self.metas).append(rec)
        if entry.get("heading"):
            slide = self._current_slide()
            if slide is not None and slide["title"] is None:
                slide["title"] = " ".join("".join(slide["title_parts"]).split())

    def handle_data(self, data):
        if self.in_svg or self.in_script_style:
            return
        claim = self._current_claim()
        if claim is not None:
            claim["text_parts"].append(data)
        if self.pilot_depth > 0 and claim is None:
            self.pilot_text_parts.append(data)
        slide = self._current_slide()
        if slide is not None:
            for entry in self.stack:
                if entry.get("heading"):
                    slide["title_parts"].append(data)
                    break
            if any("kicker" in e.get("cls", "") for e in self.stack) and ("[пилот" in data or "[опыт" in data):
                slide["has_pilot_label"] = True
        if ("[пилот" in data or "[опыт" in data) and self.pilot_depth > 0:
            for entry in reversed(self.stack):
                if entry.get("pilot_block") is not None:
                    entry["pilot_block"]["label"] = True
                    break

    def finish(self):
        if self.stack:
            self.errors.append(f"unbalanced markup: unclosed {[e['tag'] for e in self.stack]}")
        for i, block in enumerate(self.pilot_blocks):
            if not block["label"]:
                self.errors.append(f"pilot block #{i+1}: without visible [пилот v1]/[опыт v2] label")
        for i, slide in enumerate(self.slide_records):
            if slide["source"] == "pilot":
                if not slide["has_pilot_label"]:
                    self.errors.append(f"slide #{i+1}: pilot slide without visible [пилот v1]/[опыт v2] kicker label")
                if not slide["blocks"]:
                    self.errors.append(f"slide #{i+1}: pilot slide without pilot block/container")
            if slide["claims"] and not slide["blocks"]:
                self.errors.append(f"slide #{i+1}: pilot claims without pilot block/container")


def verify_html(text, bundle, errors):
    if not text or not text.strip():
        errors.append("presentation.html: empty file")
        return None
    parser = SlideParser()
    try:
        parser.feed(text)
        parser.close()
    except Exception as exc:  # noqa: BLE001
        errors.append(f"presentation.html: parse error {exc}")
        return None
    parser.finish()
    for e in parser.errors:
        errors.append(f"presentation.html: {e}")
    if not (12 <= len(parser.slide_records) <= 14):
        errors.append(f"presentation.html: slide count {len(parser.slide_records)} not in 12..14")
    if parser.slide_records:
        first_title = parser.slide_records[0]["title"]
        if parser.slide_records[0].get("title_tag") != "h1":
            errors.append(f"presentation.html: slide 1 title must be <h1>, got <{parser.slide_records[0].get('title_tag')}>")
        if first_title != REQUIRED_TITLE:
            errors.append(f"presentation.html: slide 1 <h1> {first_title!r} != required {REQUIRED_TITLE!r}")
    if parser.svg_count != 4:
        errors.append(f"presentation.html: inline <svg> count {parser.svg_count} != 4")
    if re.search(r"url\s*\(", text):
        errors.append("presentation.html: CSS url() forbidden (self-contained file)")
    if "@import" in text:
        errors.append("presentation.html: @import forbidden")
    if "@media print" not in text:
        errors.append("presentation.html: @media print missing")
    if "ArrowRight" not in text or "ArrowLeft" not in text:
        errors.append("presentation.html: keyboard navigation (ArrowRight/ArrowLeft) missing")
    if not parser.pilot_blocks:
        errors.append("presentation.html: no data-source=\"pilot\" block")
    # Inline SVG must be the verbatim <svg>...</svg> element of the pinned source file,
    # wrapped in a div.chart carrying data-chart (never inside the original SVG).
    found = {}
    for m in re.finditer(r'<div\b[^>]*\bdata-chart="([^"]+)"[^>]*>\s*(<svg\b.*?</svg>)\s*</div>', text, re.S):
        found[m.group(1)] = m.group(2)
    if set(found.keys()) != set(CHART_HASHES.keys()):
        errors.append(f"presentation.html: chart names {sorted(found)} != {sorted(CHART_HASHES)}")
    for name, want in CHART_HASHES.items():
        path = CHART_PATHS[name]
        try:
            raw_bytes = path.read_bytes()
        except Exception as exc:  # noqa: BLE001
            errors.append(f"presentation.html: chart {name} source unavailable ({path}): {exc}")
            continue
        digest = hashlib.sha256(raw_bytes).hexdigest()
        if digest != want:
            errors.append(f"presentation.html: chart {name} source SHA-256 mismatch (expected {want}, got {digest})")
        sm = re.search(r"<svg\b.*?</svg>", raw_bytes.decode("utf-8"), re.S)
        source_element = sm.group(0) if sm else None
        if name in found and found[name] != source_element:
            errors.append(f"presentation.html: chart {name} inline <svg> element is not verbatim equal to the source file element")
    claim_profiles = set()
    for rec in parser.claims + parser.metas:
        raw = rec["claim"]
        kind = rec["kind"]
        checked = check_claim_tuple(raw, bundle, "presentation.html", errors, kind)
        if not rec["inside_pilot"]:
            errors.append(f"presentation.html: {kind} {raw!r} outside data-source=\"pilot\"")
        if checked is None:
            continue
        parts, value = checked
        exp_label = canonical_label(parts)
        if rec.get("label", "") != exp_label:
            errors.append(f"presentation.html: data-label {rec.get('label')!r} != canonical {exp_label!r} for {raw!r}")
        exp_visible = f"{exp_label} {expected_visible(parts, value)}"
        if rec.get("text", "") != exp_visible:
            errors.append(f"presentation.html: visible {kind} {rec.get('text')!r} != expected {exp_visible!r} for {raw!r}")
        if kind == "claim" and rec["inside_pilot"]:
            claim_profiles.add(parts[2])
    engine_profiles = {
        "Avalanche": {"avalanche-snow32", "avalanche-snow43"},
        "Besu QBFT": {"besu-qbft"},
        "Fabric Raft": {"fabric-raft"},
        "Fabric SmartBFT": {"fabric-smartbft"},
    }
    for engine, profiles in engine_profiles.items():
        if not claim_profiles & profiles:
            errors.append(f"presentation.html: no validated data-claim for {engine}")
    pilot_text = " ".join(" ".join(parser.pilot_text_parts).split())
    scan_unmarked(pilot_text, "presentation.html", errors)
    scan_forbidden(text, "presentation.html", errors)
    return parser


CLAIM_RE = re.compile(r"<!--\s*(claim|meta):(\S+?)\s*-->(.*?)<!--\s*/\1\s*-->", re.S)
PILOT_TOKEN_RE = re.compile(r"<!--\s*(pilot-section:start|pilot-section:end)\s*-->")


NOTE_LINE_RE = re.compile(r"(?m)^> Заметка докладчику.*$")
CUE_RE = re.compile(r"\[[^\]\n]*\](?=\s*<!--\s*(?:claim|meta):)")


def strip_nonspoken(text):
    text = NOTE_LINE_RE.sub("", text)
    text = CUE_RE.sub("", text)
    return text


def count_words(text):
    text = re.sub(r"<!--.*?-->", " ", text, flags=re.S)
    return len(re.findall(r"[A-Za-zА-Яа-яЁё]+(?:-[A-Za-zА-Яа-яЁё]+)*|\d+(?:[.,]\d+)?", text))


def strip_pilot_sections(text):
    spans = []
    depth = 0
    start = None
    for tok in PILOT_TOKEN_RE.finditer(text):
        if tok.group(1) == "pilot-section:start":
            if depth == 0:
                start = tok.end()
            depth += 1
        else:
            if depth == 1 and start is not None:
                spans.append((start, tok.start()))
            depth = max(0, depth - 1)
    kept = []
    pos = 0
    for a, b in spans:
        kept.append(text[pos:a])
        pos = b
    kept.append(text[pos:])
    return "".join(kept), spans


def pilot_sections_md(text, where, errors):
    sections = []
    depth = 0
    start = None
    for tok in PILOT_TOKEN_RE.finditer(text):
        if tok.group(1) == "pilot-section:start":
            if depth:
                errors.append(f"{where}: nested pilot-section:start")
            depth = 1
            start = tok.end()
        else:
            if not depth:
                errors.append(f"{where}: pilot-section:end without start")
            else:
                sections.append(text[start:tok.start()])
                depth = 0
                start = None
    if depth:
        errors.append(f"{where}: unterminated pilot-section:start")
    return sections


def parse_mmss(mm, ss, where, raw, errors):
    mm_i, ss_i = int(mm), int(ss)
    if ss_i >= 60 or mm_i >= 60:
        errors.append(f"{where}: invalid MM:SS time {raw!r}")
        return None
    return mm_i * 60 + ss_i


def _clean_outside_pilot(block_text):
    block_text = NOTE_LINE_RE.sub("", block_text)
    outside, _spans = strip_pilot_sections(block_text)
    outside = CLAIM_RE.sub(" ", outside)
    outside = re.sub(r"<!--.*?-->", " ", outside, flags=re.S)
    return " ".join(outside.split())


def verify_script(text, bundle, errors, html_slide_count=None, slide_sources=None):
    if not text or not text.strip():
        errors.append("speaker-script.md: empty file")
        return
    m_main = re.search(r"^## Основная речь.*$", text, re.M)
    m_qa = re.search(r"^## Резерв Q&A.*$", text, re.M)
    if not m_main:
        errors.append("speaker-script.md: '## Основная речь' heading missing")
        return
    main = text[m_main.end():m_qa.start()] if m_qa else text[m_main.end():]
    qa = text[m_qa.end():] if m_qa else ""
    for m in re.finditer(r"(\d{2}):(\d{2})", main):
        parse_mmss(m.group(1), m.group(2), "speaker-script.md", m.group(0), errors)
    heading_lines = [ln for ln in main.splitlines() if ln.startswith("###")]
    slide_numbers = []
    for ln in heading_lines:
        nm = re.match(r"###\s+Слайд\s+(\d+)\b", ln)
        if not nm:
            errors.append(f"speaker-script.md: heading without slide number: {ln.strip()!r}")
        else:
            slide_numbers.append(int(nm.group(1)))
    if html_slide_count:
        if slide_numbers != list(range(1, html_slide_count + 1)):
            errors.append(f"speaker-script.md: slide headings {slide_numbers} != 1..{html_slide_count} from presentation.html")
    if not heading_lines:
        errors.append("speaker-script.md: no slide headings in main speech")
    intervals = []
    for ln in heading_lines:
        im = re.search(r"(\d{2}):(\d{2})\s*[–—-]\s*(\d{2}):(\d{2})", ln)
        if not im:
            errors.append(f"speaker-script.md: slide heading missing duration: {ln.strip()!r}")
            continue
        s = parse_mmss(im.group(1), im.group(2), "speaker-script.md", im.group(0), errors)
        e = parse_mmss(im.group(3), im.group(4), "speaker-script.md", im.group(0), errors)
        if s is not None and e is not None:
            intervals.append((s, e, im.group(0)))
    if intervals:
        if intervals[0][0] != 0:
            errors.append(f"speaker-script.md: first interval starts at {intervals[0][2]!r}, expected 00:00")
        for i in range(1, len(intervals)):
            if intervals[i][0] != intervals[i - 1][1]:
                errors.append(f"speaker-script.md: non-contiguous timing {intervals[i-1][2]!r} -> {intervals[i][2]!r}")
        for s, e, raw in intervals:
            if e <= s:
                errors.append(f"speaker-script.md: interval {raw!r} end <= start (negative/zero duration)")
        total = intervals[-1][1]
        if total != SPEECH_SECONDS:
            errors.append(f"speaker-script.md: main speech ends at {total}s, expected exactly {SPEECH_SECONDS}s (13:30)")
    main_no_headings = "\n".join(ln for ln in main.splitlines() if not ln.lstrip().startswith("#"))
    words = count_words(strip_nonspoken(main_no_headings))
    if not (1650 <= words <= 1850):
        errors.append(f"speaker-script.md: main speech word count {words} outside 1650..1850 (headings/Q&A excluded)")
    qa_count = len(re.findall(r"^\*\*Вопрос\s+\d+", qa or "", re.M))
    if qa_count < 8:
        errors.append(f"speaker-script.md: Q&A count {qa_count} < 8")
    heading_iter = list(re.finditer(r"(?m)^###\s+.*$", main))
    for idx, hm in enumerate(heading_iter):
        end = heading_iter[idx + 1].start() if idx + 1 < len(heading_iter) else len(main)
        block = main[hm.end():end]
        is_pilot_slide = bool(slide_sources) and idx < len(slide_sources) and slide_sources[idx] == "pilot"
        if is_pilot_slide or "[пилот" in hm.group(0) or "[опыт" in hm.group(0):
            scan_unmarked(_clean_outside_pilot(block), f"speaker-script.md slide-block#{idx+1}", errors)
    q_iter = list(re.finditer(r"(?m)^\*\*Вопрос\s+\d+.*$", qa))
    for idx, qm in enumerate(q_iter):
        end = q_iter[idx + 1].start() if idx + 1 < len(q_iter) else len(qa)
        block = qa[qm.end():end]
        outside_clean = _clean_outside_pilot(block)
        if "[пилот" in outside_clean or "[опыт" in outside_clean:
            errors.append(f"speaker-script.md Q&A-block#{idx+1}: empirical label/mention outside pilot delimiters")
        if "<!-- pilot-section:start -->" in block:
            scan_unmarked(outside_clean, f"speaker-script.md Q&A-block#{idx+1}", errors)
    for note_line in NOTE_LINE_RE.findall(text):
        if "<!-- claim:" in note_line or "<!-- meta:" in note_line:
            errors.append("speaker-script.md: non-spoken note line must not contain claim/meta markers")
    sections = pilot_sections_md(text, "speaker-script.md", errors)
    if not sections:
        errors.append("speaker-script.md: no pilot sections")
    _outside_all, section_spans = strip_pilot_sections(text)
    claim_starts = len(re.findall(r"<!--\s*(?:claim|meta):", text))
    matches = list(CLAIM_RE.finditer(text))
    if claim_starts != len(matches):
        errors.append("speaker-script.md: malformed/lone claim delimiters")
    for m in matches:
        kind, raw, visible = m.group(1), m.group(2), " ".join(m.group(3).split())
        if "<!-- claim:" in m.group(3) or "<!-- meta:" in m.group(3):
            errors.append(f"speaker-script.md: nested claim delimiter in {raw!r}")
        inside = any(a <= m.start() and m.end() <= b for a, b in section_spans)
        if not inside:
            errors.append(f"speaker-script.md: {kind} {raw!r} outside pilot section")
        checked = check_claim_tuple(raw, bundle, "speaker-script.md", errors, kind)
        if checked is None:
            continue
        parts, value = checked
        exp_visible = expected_visible(parts, value)
        if visible != exp_visible:
            errors.append(f"speaker-script.md: visible {kind} {visible!r} != expected {exp_visible!r} for {raw!r}")
        template = adjacent_template(parts, kind)
        before = text[:m.start()]
        seg_start = max(before.rfind(". "), before.rfind(".\n"), before.rfind("\n"),
                        before.rfind("<!-- /claim -->"), before.rfind("<!-- /meta -->"),
                        before.rfind("<!-- pilot-section:start -->"))
        segment = " ".join(before[seg_start:].split())
        segment = re.sub(r"<!--.*?-->", " ", segment)
        segment = " ".join(segment.split())
        if not segment.endswith(template):
            errors.append(f"speaker-script.md: adjacent label for {raw!r} must end with {template!r}, got ...{segment[-110:]!r}")
    if not matches:
        errors.append("speaker-script.md: no claim markers found")
    for idx, sec in enumerate(sections):
        sec = NOTE_LINE_RE.sub("", sec)
        stripped = CLAIM_RE.sub(" ", sec)
        stripped = re.sub(r"<!--.*?-->", " ", stripped, flags=re.S)
        scan_unmarked(" ".join(stripped.split()), f"speaker-script.md pilot-section#{idx+1}", errors)
    scan_forbidden(text, "speaker-script.md", errors)


def verify_audit(html_text, audit_text, errors, where="sources-audit.md"):
    if not audit_text or not audit_text.strip():
        errors.append(f"{where}: empty file")
        return
    if re.search(r"\bunverified\b", audit_text, re.I):
        errors.append(f"{where}: contains 'unverified'")
    scan_forbidden(audit_text, where, errors)
    bib_ids = re.findall(r'<li id="src-(B\d+)"', html_text)
    if not bib_ids:
        errors.append(f"{where}: presentation.html bibliography ids src-B* not found")
        return
    rows = {}
    for line in audit_text.splitlines():
        m = re.match(r"\|\s*(B\d+)\s*\|", line)
        if m:
            rows.setdefault(m.group(1), []).append(line)
    for bid in bib_ids:
        found = rows.get(bid, [])
        if len(found) != 1:
            errors.append(f"{where}: bibliography source {bid} must have exactly one audit row, found {len(found)}")
            continue
        row = found[0]
        columns = [column.strip() for column in row.strip().strip("|").split("|")]
        if len(columns) != 5 or not columns[3]:
            errors.append(f"{where}: audit row {bid} lacks an access status")
        if columns[-1] != "verified":
            errors.append(f"{where}: audit row {bid} lacks status verified")
        if not re.search(r"(§|таблиц|раздел|стр\.|abstract|аннотац|условия|локатор)", row, re.I):
            errors.append(f"{where}: audit row {bid} lacks a concrete locator (section/table/page/conditions)")
        if not re.search(r"(https?://|doi\.org/|DOI)", row, re.I):
            errors.append(f"{where}: audit row {bid} lacks DOI/URL metadata")
    extra = set(rows) - set(bib_ids)
    if extra:
        errors.append(f"{where}: audit rows for sources not in bibliography: {sorted(extra)}")


def _norm_text(s):
    s = s.replace("\u00a0", " ").replace("—", "-").replace("–", "-")
    return " ".join(s.split()).casefold()


def claim_phrase_on_page(phrase, page_text_norm):
    pattern = r"(?<![0-9A-Za-zА-Яа-яЁё.,])" + re.escape(_norm_text(phrase)) + r"(?![0-9A-Za-zА-Яа-яЁё.,])"
    return re.search(pattern, page_text_norm) is not None


def _normalize_pdf_wrap(text):
    return re.sub(r"(?<=/) (?=[a-zа-яё])", "", _norm_text(text))


def pdf_binding_on_page(label, visible, page_text):
    binding = _normalize_pdf_wrap(f"{label} {visible}")
    return claim_phrase_on_page(binding, _normalize_pdf_wrap(page_text))


def verify_pdf(pdf_path, parser, bundle, errors):
    pdfinfo = shutil.which("pdfinfo")
    pdftotext = shutil.which("pdftotext")
    if not pdfinfo or not pdftotext:
        errors.append("presentation.pdf: pdfinfo/pdftotext (Poppler) not available")
        return
    pdf_path = Path(pdf_path)
    try:
        size = pdf_path.stat().st_size
    except Exception as exc:  # noqa: BLE001
        errors.append(f"presentation.pdf: cannot stat {pdf_path}: {exc}")
        return
    if size >= PDF_SIZE_LIMIT:
        errors.append(f"presentation.pdf: size {size} >= {PDF_SIZE_LIMIT}")
    slides = parser.slide_records if parser else []
    try:
        info = subprocess.run([pdfinfo, "-f", "1", "-l", str(max(1, len(slides))), str(pdf_path)],
                              capture_output=True, text=True, timeout=60, check=True).stdout
    except Exception as exc:  # noqa: BLE001
        errors.append(f"presentation.pdf: pdfinfo failed: {exc}")
        return
    m_pages = re.search(r"^Pages:\s*(\d+)", info, re.M)
    if not m_pages:
        errors.append("presentation.pdf: pdfinfo lacks Pages")
        return
    pages = int(m_pages.group(1))
    if pages != len(slides):
        errors.append(f"presentation.pdf: page count {pages} != HTML slide count {len(slides)}")
        return
    dimensions = {int(page): (float(width), float(height)) for page, width, height in re.findall(
        r"^Page\s+(\d+) size:\s*([\d.]+)\s*x\s*([\d.]+)\s*pts", info, re.M)}
    slide_phrases = _slide_phrases_from_html(parser, bundle)
    for idx, slide in enumerate(slides, start=1):
        if idx not in dimensions:
            errors.append(f"presentation.pdf page {idx}: pdfinfo lacks page size")
        else:
            width, height = dimensions[idx]
            if min(width, height) <= 0 or abs(width * 9 - height * 16) > 1.0:
                errors.append(f"presentation.pdf page {idx}: page size {width}x{height} is not 16:9")
        try:
            page_text = subprocess.run([pdftotext, "-raw", "-f", str(idx), "-l", str(idx), str(pdf_path), "-"],
                                       capture_output=True, text=True, timeout=60, check=True).stdout
        except Exception as exc:  # noqa: BLE001
            errors.append(f"presentation.pdf: pdftotext page {idx} failed: {exc}")
            continue
        norm = _norm_text(page_text)
        title = slide.get("title") or ""
        if not _norm_text(title):
            errors.append(f"presentation.pdf page {idx}: HTML title missing")
        elif _norm_text(title) not in norm:
            errors.append(f"presentation.pdf page {idx}: slide title {title!r} not found on the same page")
        for raw, label, visible in slide_phrases[idx - 1]:
            if not pdf_binding_on_page(label, visible, page_text):
                errors.append(f"presentation.pdf page {idx}: compact binding {label!r} + {visible!r} for claim {raw!r} not found together on the same page")


def _slide_phrases_from_html(parser, bundle):
    result = [[] for _ in parser.slide_records]
    ordered = getattr(parser, "ordered_tagged", None)
    if not ordered:
        return result
    for slide_idx, raw, kind in ordered:
        try:
            parts = parse_claim(raw)
            value = lookup_value(bundle, parts, kind)
        except Exception:  # noqa: BLE001 - HTML verification already reported it
            continue
        if 0 <= slide_idx < len(result):
            result[slide_idx].append((raw, canonical_label(parts), expected_visible(parts, value)))
    return result


def _load_json(path, pin, label, errors):
    try:
        data_bytes = Path(path).read_bytes()
        data = json.loads(data_bytes.decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        errors.append(f"{label}: cannot load {path}: {exc}")
        return None
    digest = hashlib.sha256(data_bytes).hexdigest()
    if digest != pin:
        if label == "summary.json":
            errors.append(
                f"summary.json SHA-256 mismatch (expected {pin}, got {digest}): "
                "regenerate pilot chart projections for this summary and refresh trusted provenance")
        else:
            errors.append(f"{label}: SHA-256 mismatch (expected {pin}, got {digest})")
    return data


def verify(html_path=DEFAULT_HTML, script_path=DEFAULT_SCRIPT, summary_path=DEFAULT_SUMMARY,
           pdf_path=DEFAULT_PDF, v2_summary_path=DEFAULT_V2_SUMMARY, v1mech_path=DEFAULT_V1MECH,
           audit_path=DEFAULT_AUDIT):
    errors = []
    v1 = _load_json(summary_path, SUMMARY_SHA256, "summary.json", errors)
    v2 = _load_json(v2_summary_path, V2_SUMMARY_SHA256, "summary-v2.json", errors)
    v1mech = _load_json(v1mech_path, V1MECH_SHA256, "v1-mechanisms.json", errors)
    if v1 is None or v2 is None or v1mech is None:
        return errors
    bundle = {"v1": v1, "v2": v2, "v1mech": v1mech}
    try:
        html_text = Path(html_path).read_text(encoding="utf-8")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"presentation.html: cannot read: {exc}")
        html_text = ""
    try:
        script_text = Path(script_path).read_text(encoding="utf-8")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"speaker-script.md: cannot read: {exc}")
        script_text = ""
    try:
        audit_text = Path(audit_path).read_text(encoding="utf-8") if audit_path else ""
    except Exception as exc:  # noqa: BLE001
        errors.append(f"sources-audit.md: cannot read {audit_path}: {exc}")
        audit_text = ""
    parser = verify_html(html_text, bundle, errors)
    slide_count = len(parser.slide_records) if parser else 0
    slide_sources = [s["source"] for s in parser.slide_records] if parser else []
    verify_script(script_text, bundle, errors, slide_count or None, slide_sources)
    if html_text:
        verify_audit(html_text, audit_text, errors)
    if parser:
        verify_pdf(pdf_path, parser, bundle, errors)
    return errors


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    html = Path(argv[0]) if len(argv) > 0 else DEFAULT_HTML
    script = Path(argv[1]) if len(argv) > 1 else DEFAULT_SCRIPT
    summary = Path(argv[2]) if len(argv) > 2 else DEFAULT_SUMMARY
    pdf = Path(argv[3]) if len(argv) > 3 else DEFAULT_PDF
    errors = verify(html, script, summary, pdf)
    if errors:
        for e in errors:
            print(f"FAIL: {e}")
        return 1
    print("OK: presentation, script, sources audit and PDF verified against pinned v1+v2 data")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

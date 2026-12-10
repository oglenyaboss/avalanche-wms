#!/usr/bin/env python3
"""Semantic verifier for the seminar presentation, speaker script and pilot summary."""

import hashlib
import json
import re
import sys
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_HTML = ROOT / "docs" / "seminar" / "presentation.html"
DEFAULT_SCRIPT = ROOT / "docs" / "seminar" / "speaker-script.md"
DEFAULT_SUMMARY = ROOT / "bench" / "seminar" / "results" / "summary.json"

PROFILE_DISPLAY = {
    "avalanche-snow32": "Snowman snow32",
    "avalanche-snow43": "Snowman snow43",
    "besu-qbft": "Besu QBFT",
    "fabric-raft": "Fabric Raft",
    "fabric-smartbft": "Fabric SmartBFT",
}
METRIC_DISPLAY = {
    "submit_to_observe_p50": "submit→observe p50, медиана повторов",
    "submit_to_observe_p95": "submit→observe p95, медиана повторов",
    "submit_to_observe_p99": "submit→observe p99, медиана повторов",
    "max_block_stall": "max_block_stall, медиана повторов",
    "drain": "drain, медиана повторов",
}
METRIC_UNIT = {
    "submit_to_observe_p50": "ms",
    "submit_to_observe_p95": "ms",
    "submit_to_observe_p99": "ms",
    "max_block_stall": "s",
    "drain": "s",
}
UNIT_VISIBLE = {"ms": "мс", "s": "с"}
ALLOWED_SOURCES = {"pilot"}
ALLOWED_MODES = {"baseline", "rtt50", "slow200", "kill1"}
WHITELIST = {2.0, 3.0, 4.0, 25.0, 50.0, 60.0, 73.33, 75.0, 80.0, 100.0, 180.0, 200.0, 720.0}
ALLOWED_UNIT_PAIRS = {(60.0, "с"), (60.0, "сек"), (60.0, "сек."), (60.0, "s"),
                      (180.0, "с"), (180.0, "сек"), (180.0, "сек."), (180.0, "s"),
                      (50.0, "мс"), (50.0, "ms"), (200.0, "мс"), (200.0, "ms"),
                      (25.0, "мс"), (25.0, "ms")}
SNOW_SOURCE = ROOT / "bench" / "seminar" / "results" / "charts" / "snow-kill1-height.svg"
SNOW_FOOTER_OLD = "Predictions #86 polls/block in outage (val1): snow32 ~185, snow43 ~1700"
SNOW_FOOTER_NEW = "Theoretical estimates (val1, outage): snow32 ~185, snow43 ~1700 polls/block"
CHART_HASHES = {
    "latency-by-mode-evm": "cbe140abe3d5140cc88a70b5f948c61cd0b1e75cb443133eaf44071b74663b17",
    "kill1-stall-drain-evm": "2f6526d33b2d519590dc63856a8ad663374ee6b336fdd7c6b748f5179ed36e23",
}
SUMMARY_SHA256 = "d3754bb576c903ad6099f13e0a7fa6b4b7318c0af7c44fc4826ed7893752de70"
FORBIDDEN = ["TODO", "TBD", "XXX", "??", "10.5555/296806.296824", "доверительный интервал", "доверительным интервалом"]


def fmt_value(v):
    if v is None:
        return ""
    f = float(v)
    if f == int(f):
        return str(int(f))
    return format(f, ".15g")


def canonical_label(profile, mode, metric, unit):
    return f"{PROFILE_DISPLAY[profile]} · {mode} · {METRIC_DISPLAY[metric]} ({UNIT_VISIBLE[unit]})"


def lookup(summary, profile, mode, metric):
    for pair in summary.get("pairs", []):
        if pair.get("profile") == profile and pair.get("mode") == mode:
            if not pair.get("complete"):
                return None
            if metric.startswith("submit_to_observe_"):
                pct = metric.rsplit("_", 1)[1]
                return pair.get("submit_to_observe_ms", {}).get(pct, {}).get("median")
            if metric == "max_block_stall":
                return pair.get("max_block_stall_sec", {}).get("median")
            if metric == "drain":
                return pair.get("drain_sec", {}).get("median")
            return None
    return None


def check_claim_tuple(raw, summary, fabric_status, where, errors):
    parts = raw.split(":")
    if len(parts) != 5:
        errors.append(f"{where}: malformed claim tuple {raw!r}")
        return None
    profile, mode, metric, unit, source = parts
    if profile not in PROFILE_DISPLAY:
        errors.append(f"{where}: unknown profile {profile!r}")
        return None
    if mode not in ALLOWED_MODES:
        errors.append(f"{where}: unknown mode {mode!r}")
        return None
    if metric not in METRIC_DISPLAY:
        errors.append(f"{where}: unknown metric {metric!r}")
        return None
    if unit != METRIC_UNIT[metric]:
        errors.append(f"{where}: unknown/wrong unit {unit!r} for metric {metric}")
        return None
    if source not in ALLOWED_SOURCES:
        errors.append(f"{where}: unknown source {source!r}")
        return None
    if profile.startswith("fabric-") and fabric_status != "ready":
        errors.append(f"{where}: Fabric pilot claim forbidden when fabric_status={fabric_status!r}")
        return None
    value = lookup(summary, profile, mode, metric)
    if value is None:
        errors.append(f"{where}: no complete median for {profile}/{mode}/{metric} in summary.json")
        return None
    return parts, value


METRIC_PHRASE = {
    "submit_to_observe_p50": "медиана submit→observe p50",
    "submit_to_observe_p95": "медиана submit→observe p95",
    "submit_to_observe_p99": "медиана submit→observe p99",
    "max_block_stall": "медиана максимальной паузы",
    "drain": "медиана доводки после окна отправки",
}


def adjacent_template(profile, mode, metric):
    return f"Для {PROFILE_DISPLAY[profile]} в {mode} {METRIC_PHRASE[metric]} —"


def expected_visible(raw, value):
    _profile, _mode, _metric, unit, _source = raw.split(":")
    return f"{fmt_value(value)} {UNIT_VISIBLE[unit]}"


def expected_visible_html(raw, value):
    profile, mode, metric, unit, _source = raw.split(":")
    return f"{canonical_label(profile, mode, metric, unit)} {fmt_value(value)} {UNIT_VISIBLE[unit]}"


QUANT_RE = re.compile(r"(?<![A-Za-zА-Яа-яЁё0-9])([-−]?)(\d+(?:[.,]\d+)?)\s*(мс|ms|сек\.?|TPS|тпс|с)?(?![A-Za-zА-Яа-яЁё0-9])")
FABRIC_ALIAS_RE = re.compile(r"(?<![A-Za-zА-Яа-яЁё])(fabric|raft|smart\s*bft|etcdraft)(?![A-Za-zА-Яа-яЁё])", re.I)


def scan_unmarked(text, fabric_status, where, errors):
    if fabric_status != "ready":
        for sentence in re.split(r"(?<=[.!?])\s+|;\s*|\n+", text):
            if FABRIC_ALIAS_RE.search(sentence) and QUANT_RE.search(sentence):
                errors.append(f"{where}: Fabric alias with number in pilot section while fabric_status={fabric_status!r}: {sentence.strip()[:120]!r}")
    for m in QUANT_RE.finditer(text):
        negative = bool(m.group(1))
        val = float(m.group(2).replace(",", "."))
        unit = m.group(3)
        if negative:
            errors.append(f"{where}: unmarked negative quantity {m.group(0)!r} in pilot section")
        elif unit:
            if (val, unit) not in ALLOWED_UNIT_PAIRS:
                errors.append(f"{where}: unmarked measured quantity {m.group(0)!r} in pilot section")
        elif val not in WHITELIST:
            errors.append(f"{where}: unmarked number {m.group(2)!r} in pilot section")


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


class SlideParser(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack = []  # dicts: tag, pilot, claim(rec|None), slide(rec|None)
        self.slide_records = []
        self.pilot_depth = 0
        self.pilot_text_parts = []
        self.in_svg = 0
        self.in_script_style = 0
        self.claims = []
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
        if tag == "section" and "slide" in (ad.get("class") or "").split():
            self.slide_records.append({"pilot_container": ad.get("data-source") == "pilot",
                                       "has_label": False, "claims": 0, "blocks": 0})
        if tag == "svg":
            self.svg_count += 1
            self.in_svg += 1
        if tag in ("script", "style"):
            self.in_script_style += 1
        if tag in RESOURCE_TAGS:
            self.errors.append(f"resource-loading <{tag}> tag forbidden")
        for attr, val in attrs:
            if attr in RESOURCE_ATTRS and val is not None:
                if tag == "a" and attr == "href" and (val.startswith("https://") or val.startswith("#")):
                    continue
                self.errors.append(f"external/resource attribute {attr}={val!r} on <{tag}> forbidden")
        is_pilot = ad.get("data-source") == "pilot"
        if is_pilot and self.pilot_depth > 0:
            self.errors.append("nested data-source=\"pilot\" container")
        pilot_block = None
        if is_pilot:
            slide_rec = self.slide_records[-1] if (tag == "section" and "slide" in (ad.get("class") or "").split()) else self._current_slide()
            pilot_block = {"label": False, "slide": slide_rec}
            self.pilot_blocks.append(pilot_block)
            if slide_rec is not None:
                slide_rec["blocks"] += 1
        claim_rec = None
        if tag == "span" and ad.get("data-claim") is not None:
            if self._current_claim() is not None:
                self.errors.append("nested data-claim span")
            claim_rec = {"inside_pilot": self.pilot_depth > 0 or is_pilot,
                         "claim": ad.get("data-claim", ""), "label": ad.get("data-label", ""), "text_parts": []}
            slide = self._current_slide()
            if slide is not None:
                slide["claims"] += 1
        if tag not in VOID_TAGS:
            entry = {"tag": tag, "pilot": is_pilot, "pilot_block": pilot_block, "claim": claim_rec, "cls": ad.get("class") or "",
                     "slide": self.slide_records[-1] if (tag == "section" and "slide" in (ad.get("class") or "").split()) else None}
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
            # recover: pop until matching tag if present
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
            self.claims.append(rec)

    def handle_data(self, data):
        if self.in_svg or self.in_script_style:
            return
        claim = self._current_claim()
        if claim is not None:
            claim["text_parts"].append(data)
        if self.pilot_depth > 0 and claim is None:
            self.pilot_text_parts.append(data)
        slide = self._current_slide()
        if slide is not None and "[пилот]" in data and any("kicker" in e.get("cls", "") for e in self.stack):
            slide["has_label"] = True
        if "[пилот]" in data and self.pilot_depth > 0:
            for entry in reversed(self.stack):
                if entry.get("pilot_block") is not None:
                    entry["pilot_block"]["label"] = True
                    break

    def finish(self):
        if self.stack:
            self.errors.append(f"unbalanced markup: unclosed {[e['tag'] for e in self.stack]}")
        for i, block in enumerate(self.pilot_blocks):
            if not block["label"]:
                self.errors.append(f"pilot block #{i+1}: without visible [пилот] label")
        for i, slide in enumerate(self.slide_records):
            if slide["has_label"] and not slide["blocks"]:
                self.errors.append(f"slide #{i+1}: visible [пилот] kicker label without pilot block/container")
            if slide["claims"] and not slide["blocks"]:
                self.errors.append(f"slide #{i+1}: pilot claims without pilot block/container")


def verify_html(text, summary, fabric_status, errors):
    if not text or not text.strip():
        errors.append("presentation.html: empty file")
        return
    parser = SlideParser()
    try:
        parser.feed(text)
        parser.close()
    except Exception as exc:  # noqa: BLE001
        errors.append(f"presentation.html: parse error {exc}")
        return
    parser.finish()
    for e in parser.errors:
        errors.append(f"presentation.html: {e}")
    if not (13 <= len(parser.slide_records) <= 14):
        errors.append(f"presentation.html: slide count {len(parser.slide_records)} not in 13..14")
    if parser.svg_count != 3:
        errors.append(f"presentation.html: inline <svg> count {parser.svg_count} != 3")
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
    found = {}
    for m in re.finditer(r"<svg\b[^>]*\bdata-chart=\"([^\"]+)\"[^>]*>.*?</svg>", text, re.S):
        name = m.group(1)
        raw = re.sub(r'\sdata-chart="[^"]*"', "", m.group(0))
        raw = re.sub(r'\sclass="chart"', "", raw)
        raw = re.sub(r"^\s*<\?xml[^>]*\?>\s*", "", raw).strip()
        found[name] = hashlib.sha256(raw.encode()).hexdigest()
    expected_charts = set(CHART_HASHES.keys()) | {"snow-kill1-height"}
    if set(found.keys()) != expected_charts:
        errors.append(f"presentation.html: chart names {sorted(found)} != {sorted(expected_charts)}")
    for name, want in CHART_HASHES.items():
        if name in found and found[name] != want:
            errors.append(f"presentation.html: chart {name} hash mismatch (tampered or wrong source)")
    # Snow chart is bound to the current committed source artifact at verify time.
    try:
        snow_source_raw = Path(SNOW_SOURCE).read_text(encoding="utf-8")
    except Exception as exc:  # noqa: BLE001
        errors.append(f"presentation.html: snow chart source unavailable ({SNOW_SOURCE}): {exc}")
        snow_source_raw = None
    if snow_source_raw is not None:
        if snow_source_raw.count(SNOW_FOOTER_OLD) != 1:
            errors.append("presentation.html: snow chart source altered (expected exactly one #86 footer line to substitute)")
        else:
            snow_canonical = re.sub(r"^\s*<\?xml[^>]*\?>\s*", "", snow_source_raw.replace(SNOW_FOOTER_OLD, SNOW_FOOTER_NEW)).strip()
            snow_inline = None
            m_snow = re.search(r'<svg\b[^>]*\bdata-chart="snow-kill1-height"[^>]*>.*?</svg>', text, re.S)
            if m_snow:
                snow_inline = re.sub(r'\sclass="chart"', "", re.sub(r'\sdata-chart="[^"]*"', "", m_snow.group(0))).strip()
            if snow_inline != snow_canonical:
                errors.append("presentation.html: snow-kill1-height inline SVG is not normalized-equivalent to committed source bench/seminar/results/charts/snow-kill1-height.svg (with the single allowed footer substitution)")
    if not parser.claims:
        errors.append("presentation.html: no data-claim spans found")
    for rec in parser.claims:
        raw = rec["claim"]
        checked = check_claim_tuple(raw, summary, fabric_status, "presentation.html", errors)
        if not rec["inside_pilot"]:
            errors.append(f"presentation.html: claim {raw!r} outside data-source=\"pilot\"")
        if checked is None:
            continue
        _parts, value = checked
        exp_label = canonical_label(raw.split(":")[0], raw.split(":")[1], raw.split(":")[2], raw.split(":")[3])
        if rec.get("label", "") != exp_label:
            errors.append(f"presentation.html: data-label {rec.get('label')!r} != canonical {exp_label!r} for {raw!r}")
        exp_visible = expected_visible_html(raw, value)
        if rec.get("text", "") != exp_visible:
            errors.append(f"presentation.html: visible claim {rec.get('text')!r} != expected {exp_visible!r} for {raw!r}")
    pilot_text = " ".join(" ".join(parser.pilot_text_parts).split())
    scan_unmarked(pilot_text, fabric_status, "presentation.html", errors)
    scan_forbidden(text, "presentation.html", errors)
    _no_svg = re.sub(r"<svg\b[^>]*>.*?</svg>", " ", text, flags=re.S)
    if "1924" in _no_svg or "3694" in _no_svg:
        errors.append("presentation.html: WMS internals figures must not appear in slides")


CLAIM_RE = re.compile(r"<!--\s*claim:(\S+?)\s*-->(.*?)<!--\s*/claim\s*-->", re.S)
PILOT_TOKEN_RE = re.compile(r"<!--\s*(pilot-section:start|pilot-section:end)\s*-->")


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


def scan_block_outside_pilot(block_text, is_pilot_heading, where, fabric_status, errors):
    outside, _spans = strip_pilot_sections(block_text)
    outside = CLAIM_RE.sub(" ", outside)
    outside = re.sub(r"<!--.*?-->", " ", outside, flags=re.S)
    outside = " ".join(outside.split())
    if is_pilot_heading:
        scan_unmarked(outside, fabric_status, where, errors)


def verify_script(text, summary, fabric_status, errors, html_slide_count=None):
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
    # every time-like token in main must be valid MM:SS
    for m in re.finditer(r"(\d{2}):(\d{2})", main):
        parse_mmss(m.group(1), m.group(2), "speaker-script.md", m.group(0), errors)
    intervals = []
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
        if not (13 * 60 <= total <= 14 * 60):
            errors.append(f"speaker-script.md: main speech ends at {total}s, outside 13:00-14:00")
    main_no_headings = "\n".join(ln for ln in main.splitlines() if not ln.lstrip().startswith("#"))
    words = count_words(main_no_headings)
    if not (1650 <= words <= 1850):
        errors.append(f"speaker-script.md: main speech word count {words} outside 1650..1850 (headings/Q&A excluded)")
    qa_count = len(re.findall(r"^\*\*Вопрос\s+\d+", qa or "", re.M))
    if qa_count < 8:
        errors.append(f"speaker-script.md: Q&A count {qa_count} < 8")
    # main blocks by ### heading: [пилот] blocks must keep empirical text inside delimiters
    heading_iter = list(re.finditer(r"(?m)^###\s+.*$", main))
    for idx, hm in enumerate(heading_iter):
        end = heading_iter[idx + 1].start() if idx + 1 < len(heading_iter) else len(main)
        block = main[hm.end():end]
        scan_block_outside_pilot(block, "[пилот]" in hm.group(0), f"speaker-script.md slide-block#{idx+1}", fabric_status, errors)
    # Q&A blocks by **Вопрос lines (question line itself excluded from scanning)
    q_iter = list(re.finditer(r"(?m)^\*\*Вопрос\s+\d+.*$", qa))
    for idx, qm in enumerate(q_iter):
        end = q_iter[idx + 1].start() if idx + 1 < len(q_iter) else len(qa)
        block = qa[qm.end():end]
        outside, _ = strip_pilot_sections(block)
        outside_clean = " ".join(re.sub(r"<!--.*?-->", " ", outside, flags=re.S).split())
        if "[пилот]" in outside_clean:
            errors.append(f"speaker-script.md Q&A-block#{idx+1}: [пилот] label/mention outside pilot delimiters")
        if "[пилот]" in block or "<!-- pilot-section:start -->" in block:
            scan_unmarked(outside_clean, fabric_status, f"speaker-script.md Q&A-block#{idx+1}", errors)
    sections = pilot_sections_md(text, "speaker-script.md", errors)
    if not sections:
        errors.append("speaker-script.md: no pilot sections")
    _outside_all, section_spans = strip_pilot_sections(text)
    claim_starts = len(re.findall(r"<!--\s*claim:", text))
    claim_ends = len(re.findall(r"<!--\s*/claim\s*-->", text))
    matches = list(CLAIM_RE.finditer(text))
    if claim_starts != len(matches) or claim_ends != len(matches):
        errors.append("speaker-script.md: malformed/lone claim delimiters")
    claims_found = 0
    for m in matches:
        claims_found += 1
        raw, visible = m.group(1), " ".join(m.group(2).split())
        if "<!-- claim:" in m.group(2):
            errors.append(f"speaker-script.md: nested claim delimiter in {raw!r}")
        inside = any(a <= m.start() and m.end() <= b for a, b in section_spans)
        if not inside:
            errors.append(f"speaker-script.md: claim {raw!r} outside pilot section")
        checked = check_claim_tuple(raw, summary, fabric_status, "speaker-script.md", errors)
        if checked is None:
            continue
        _parts, value = checked
        exp_visible = expected_visible(raw, value)
        if visible != exp_visible:
            errors.append(f"speaker-script.md: visible claim {visible!r} != expected {exp_visible!r} for {raw!r}")
        _prof, _mode, _metric, _unit, _src = raw.split(":")
        template = adjacent_template(_prof, _mode, _metric)
        before = text[:m.start()]
        seg_start = max(before.rfind(". "), before.rfind(".\n"), before.rfind("\n"),
                        before.rfind("<!-- /claim -->"), before.rfind("<!-- pilot-section:start -->"))
        segment = " ".join(before[seg_start:].split())
        segment = re.sub(r"<!--.*?-->", " ", segment)
        segment = " ".join(segment.split())
        if not segment.endswith(template):
            errors.append(f"speaker-script.md: adjacent label for {raw!r} must end with {template!r}, got ...{segment[-90:]!r}")
    if claims_found == 0:
        errors.append("speaker-script.md: no claim markers found")
    for idx, sec in enumerate(sections):
        stripped = CLAIM_RE.sub(" ", sec)
        stripped = re.sub(r"<!--.*?-->", " ", stripped, flags=re.S)
        scan_unmarked(" ".join(stripped.split()), fabric_status, f"speaker-script.md pilot-section#{idx+1}", errors)
    scan_forbidden(text, "speaker-script.md", errors)


def verify(html_path=DEFAULT_HTML, script_path=DEFAULT_SCRIPT, summary_path=DEFAULT_SUMMARY):
    errors = []
    try:
        summary_bytes = Path(summary_path).read_bytes()
        summary = json.loads(summary_bytes.decode("utf-8"))
    except Exception as exc:  # noqa: BLE001
        return [f"summary.json: cannot load: {exc}"]
    digest = hashlib.sha256(summary_bytes).hexdigest()
    if digest != SUMMARY_SHA256:
        errors.append(
            f"summary.json SHA-256 mismatch (expected {SUMMARY_SHA256}, got {digest}): "
            "regenerate pilot chart projections for this summary and refresh trusted provenance")
    fabric_status = summary.get("fabric_status", "")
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
    html_slide_count = len(re.findall(r'<section\b[^>]*\bclass="[^"]*\bslide\b[^"]*"', html_text))
    verify_html(html_text, summary, fabric_status, errors)
    verify_script(script_text, summary, fabric_status, errors, html_slide_count or None)
    return errors


def main(argv=None):
    argv = list(sys.argv[1:] if argv is None else argv)
    html = Path(argv[0]) if len(argv) > 0 else DEFAULT_HTML
    script = Path(argv[1]) if len(argv) > 1 else DEFAULT_SCRIPT
    summary = Path(argv[2]) if len(argv) > 2 else DEFAULT_SUMMARY
    errors = verify(html, script, summary)
    if errors:
        for e in errors:
            print(f"FAIL: {e}")
        return 1
    print("OK: presentation, script and pilot claims verified against summary.json")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import verify  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HTML = ROOT / "docs" / "seminar" / "presentation.html"
SCRIPT = ROOT / "docs" / "seminar" / "speaker-script.md"
SUMMARY = ROOT / "bench" / "seminar" / "results" / "summary.json"
V2_SUMMARY = ROOT / "bench" / "seminar" / "results-v2" / "summary-v2.json"
V1MECH = ROOT / "bench" / "seminar" / "results-v2" / "v1-mechanisms.json"
AUDIT = ROOT / "docs" / "seminar" / "sources-audit.md"


def load_bundle():
    return {
        "v1": json.loads(SUMMARY.read_text(encoding="utf-8")),
        "v2": json.loads(V2_SUMMARY.read_text(encoding="utf-8")),
        "v1mech": json.loads(V1MECH.read_text(encoding="utf-8")),
    }


class VerifyMutationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="seminar-verify-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.html_text = HTML.read_text(encoding="utf-8")
        self.script_text = SCRIPT.read_text(encoding="utf-8")
        self.audit_text = AUDIT.read_text(encoding="utf-8")

    def run_verify(self, html_text=None, script_text=None, summary_path=None, pdf_path=None, v2_path=None, audit_text=None):
        h = self.tmp / "presentation.html"
        s = self.tmp / "speaker-script.md"
        a = self.tmp / "sources-audit.md"
        h.write_text(self.html_text if html_text is None else html_text, encoding="utf-8")
        s.write_text(self.script_text if script_text is None else script_text, encoding="utf-8")
        a.write_text(self.audit_text if audit_text is None else audit_text, encoding="utf-8")
        kwargs = {}
        if pdf_path is not None:
            kwargs["pdf_path"] = pdf_path
        if v2_path is not None:
            kwargs["v2_summary_path"] = v2_path
        return verify.verify(h, s, summary_path or SUMMARY, audit_path=a, **kwargs)

    def assertFails(self, errors):
        self.assertTrue(errors, "expected verifier to reject mutated copy")

    def test_clean_files_pass(self):
        self.assertEqual([], self.run_verify())

    def test_live_fabric_smartbft_claim_is_accepted(self):
        raw = "v1:pilot:fabric-smartbft:4:2s:kill1:median:p95:ms:complete"
        self.assertIn(raw, self.html_text)
        parts = verify.parse_claim(raw)
        self.assertEqual(205, verify.lookup_value(load_bundle(), parts, "claim"))
        self.assertEqual([], self.run_verify())

    def test_swap_visible_labels_only(self):
        mutated = self.html_text.replace(
            "Besu QBFT · v2 C · N4", "Snowman snow43 · v2 C · N4", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_change_visible_unit_only(self):
        mutated = self.html_text.replace("205 мс</span>", "205 ms</span>", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_change_visible_value_only(self):
        mutated = self.html_text.replace("205 мс</span>", "206 мс</span>", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_swap_version_v1_v2_rejected(self):
        mutated = self.html_text.replace(
            "v1:pilot:fabric-smartbft:4:2s:kill1:median:p95:ms:complete",
            "v2:pilot:fabric-smartbft:4:2s:kill1:median:p95:ms:complete", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_swap_n4_n7_rejected(self):
        mutated = self.html_text.replace(
            "v2:scale:besu-qbft:4:na:rtt50:median:net_kb_action:kb:complete",
            "v2:scale:besu-qbft:7:na:rtt50:median:net_kb_action:kb:complete", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_swap_rep2_rep3_labels_rejected(self):
        self.assertIn("2213 мс", self.html_text)
        self.assertIn("2214 мс", self.html_text)
        label2 = "Fabric Raft · v1 · N4 · BT 2s · rtt50 · rep 2, p95 · 2/3"
        label3 = "Fabric Raft · v1 · N4 · BT 2s · rtt50 · rep 3, p95 · 2/3"
        mutated = self.html_text.replace(
            "v1:pilot:fabric-raft:4:2s:rtt50:rep-2:p95:ms:partial_2of3", "PLACEHOLDER_REP", 1)
        mutated = mutated.replace(
            "v1:pilot:fabric-raft:4:2s:rtt50:rep-3:p95:ms:partial_2of3",
            "v1:pilot:fabric-raft:4:2s:rtt50:rep-2:p95:ms:partial_2of3", 1)
        mutated = mutated.replace(
            "PLACEHOLDER_REP", "v1:pilot:fabric-raft:4:2s:rtt50:rep-3:p95:ms:partial_2of3", 1)
        # also swap the visible labels, so only the fixed values can catch the swap
        mutated = mutated.replace(label2, "PLACEHOLDER_LAB")
        mutated = mutated.replace(label3, label2)
        mutated = mutated.replace("PLACEHOLDER_LAB", label3)
        self.assertNotEqual(mutated, self.html_text)
        errors = self.run_verify(html_text=mutated)
        self.assertFails(errors)
        self.assertTrue(any("2214" in e for e in errors), errors)

    def test_remove_claim_marker_html_keeping_number(self):
        mutated, n = re.subn(r'<span data-claim="[^"]*"[^>]*>.*?</span></span>', "2213 мс", self.html_text, count=1)
        self.assertEqual(1, n)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_remove_claim_marker_script_keeping_number(self):
        mutated, n = re.subn(r"<!-- claim:.*?-->.*?<!-- /claim -->", "2213 мс", self.script_text, count=1, flags=re.S)
        self.assertEqual(1, n)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_change_digit_only_in_script_claim(self):
        mutated = self.script_text.replace("205 мс<!-- /claim -->", "206 мс<!-- /claim -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_invalid_rep_as_median_rejected(self):
        mutated = self.html_text.replace(
            "v1:pilot:fabric-raft:4:2s:rtt50:rep-3:p95:ms:partial_2of3",
            "v1:pilot:fabric-raft:4:2s:rtt50:median:p95:ms:complete", 1)
        self.assertNotEqual(mutated, self.html_text)
        errors = self.run_verify(html_text=mutated)
        self.assertFails(errors)
        self.assertTrue(any("incomplete" in e or "coverage mismatch" in e for e in errors), errors)

    def test_forbidden_doi(self):
        mutated = self.html_text.replace("</ol>", "<li>DOI: 10.5555/296806.296824</li></ol>", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_false_joint_qbft_attribution(self):
        mutated = self.html_text.replace("Enterprise Ethereum Alliance", "Saltini & Hyland-Wood, QBFT", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_external_img_instead_of_inline_svg(self):
        mutated, n = re.subn(r'<div class="chartwrap"[^>]*data-chart="batch-control-raft-smartbft"[^>]*>.*?</div>',
                             '<img src="https://example.invalid/chart.svg">', self.html_text, count=1, flags=re.S)
        self.assertEqual(1, n)
        self.assertFails(self.run_verify(html_text=mutated))

    def _mutate_last_interval(self, text, new_end):
        m = re.search(r"(?m)^(### Слайд 14[^\n]*?–)(\d{2}:\d{2})(\))", text)
        self.assertIsNotNone(m, "slide 14 heading not found")
        return text[:m.start(2)] + new_end + text[m.end(2):]

    def test_timing_shortened_to_805_rejected(self):
        mutated = self._mutate_last_interval(self.script_text, "13:25")
        self.assertNotEqual(mutated, self.script_text)
        errors = self.run_verify(script_text=mutated)
        self.assertFails(errors)
        self.assertTrue(any("exactly 810" in e for e in errors), errors)

    def test_timing_out_of_range(self):
        mutated = self._mutate_last_interval(self.script_text, "15:30")
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_chart_tampering_inline_only(self):
        idx = self.html_text.find('data-chart="batch-control-raft-smartbft"')
        self.assertGreater(idx, 0)
        head, tail = self.html_text[:idx], self.html_text[idx:]
        mutated_tail = tail.replace("2012", "2013", 1)
        self.assertNotEqual(mutated_tail, tail)
        self.assertFails(self.run_verify(html_text=head + mutated_tail))

    def test_chart_coedited_source_and_inline_rejected(self):
        name = "batch-control-raft-smartbft"
        src = Path(verify.CHART_PATHS[name]).read_text(encoding="utf-8")
        drifted = self.tmp / f"{name}.svg"
        drifted.write_text(src.replace("2012", "2013", 1), encoding="utf-8")
        idx = self.html_text.find(f'data-chart="{name}"')
        head, tail = self.html_text[:idx], self.html_text[idx:]
        mutated = head + tail.replace("2012", "2013", 1)
        with mock.patch.object(verify, "CHART_PATHS", {**verify.CHART_PATHS, name: drifted}):
            errors = self.run_verify(html_text=mutated)
        self.assertTrue(any("SHA-256 mismatch" in e and name in e for e in errors), errors)

    def test_chart_source_missing_fails(self):
        with mock.patch.object(verify, "CHART_PATHS",
                               {**verify.CHART_PATHS, "scale-n4-n7-n10": self.tmp / "no-such.svg"}):
            errors = self.run_verify()
        self.assertTrue(any("source unavailable" in e for e in errors), errors)

    def test_nested_pilot_marker_script(self):
        mutated = self.script_text.replace(
            "<!-- pilot-section:start -->",
            "<!-- pilot-section:start -->\n<!-- pilot-section:start -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_empty_html_fails_closed(self):
        self.assertFails(self.run_verify(html_text=""))

    def test_empty_script_fails_closed(self):
        self.assertFails(self.run_verify(script_text=""))

    def test_urfu_images_do_not_enable_arbitrary_resources(self):
        for src in ("https://example.invalid/logo.png", "data:image/png;base64,AAAA"):
            mutated, count = re.subn(r'(<img class="urfu-mark"[^>]*?src=")[^"]+',
                                    lambda m: m.group(1) + src, self.html_text, count=1)
            self.assertEqual(1, count)
            errors = self.run_verify(html_text=mutated)
            self.assertTrue(any("resource-loading <img>" in e for e in errors), errors)

    def test_relative_script_src_fails(self):
        mutated = self.html_text.replace("</body>", '<script defer src="./external.js"></script></body>', 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_relative_css_url_fails(self):
        mutated = self.html_text.replace("</body>", '<style>.x{background:url(./remote.svg)}</style></body>', 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_pilot_number_outside_script_markers_fails(self):
        mutated = self.script_text.replace(
            "<!-- pilot-section:end -->",
            "<!-- pilot-section:end -->\nНаш замер дал 9821 мс.\n", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_pilot_slide_without_data_source_fails(self):
        mutated = self.html_text.replace(' data-source="pilot"', "", 1)
        mutated = mutated.replace(' data-source="pilot"', "", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_pilot_slide_without_visible_label_fails(self):
        mutated = self.html_text.replace("[пилот v1] и [опыт v2] Постановка стенда", "Постановка стенда", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_removed_script_pilot_markers_around_claims_fails(self):
        mutated, opens = re.subn(r"<!-- pilot-section:start -->\n(?=Постановка стенда\.)", "", self.script_text)
        mutated, closes = re.subn(r"<!-- pilot-section:end -->\n(?=\n### Слайд 7)", "", mutated)
        self.assertEqual((1, 1), (opens, closes))
        errors = self.run_verify(script_text=mutated)
        self.assertTrue(any("outside pilot section" in e and ":rep-2:p95:" in e for e in errors), errors)

    def test_lone_claim_end_delimiter_fails(self):
        mutated = self.script_text.replace("<!-- /claim -->", "", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_invalid_seconds_in_timing_fails(self):
        mutated = re.sub(r"\(00:00–00:\d{2}\)", "(00:00–00:75)", self.script_text, count=1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_heading_missing_duration_fails(self):
        mutated = re.sub(r"(?m)^(### Слайд 1 — Титульный) \(\d{2}:\d{2}–\d{2}:\d{2}\)", r"\1", self.script_text, count=1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_relative_anchor_href_fails(self):
        mutated = self.html_text.replace("</body>", '<a href="./evil.html">x</a></body>', 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_summary_change_invalidates_charts(self):
        summary = json.loads(SUMMARY.read_text(encoding="utf-8"))
        for pair in summary["pairs"]:
            if pair["profile"] == "fabric-smartbft" and pair["mode"] == "kill1":
                pair["submit_to_observe_ms"]["p95"]["median"] = 206
        mutated_summary = self.tmp / "summary.json"
        mutated_summary.write_text(json.dumps(summary), encoding="utf-8")
        errors = self.run_verify(summary_path=mutated_summary)
        self.assertTrue(any("regenerate pilot chart projections" in e for e in errors), errors)

    def test_v2_summary_hash_mismatch_rejected(self):
        v2 = json.loads(V2_SUMMARY.read_text(encoding="utf-8"))
        v2["n10_guard"]["peak_host_cpu_pct"] = 50.0
        mutated_v2 = self.tmp / "summary-v2.json"
        mutated_v2.write_text(json.dumps(v2), encoding="utf-8")
        errors = self.run_verify(v2_path=mutated_v2)
        self.assertTrue(any("summary-v2.json" in e and "SHA-256 mismatch" in e for e in errors), errors)

    def test_unmarked_number_in_pilot_html_fails(self):
        mutated = self.html_text.replace(
            "[пилот v1] и [опыт v2] Постановка стенда",
            "[пилот v1] и [опыт v2] Постановка стенда. Замер: 9876 мс", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_unmarked_number_in_script_pilot_section_fails(self):
        mutated = self.script_text.replace(
            "<!-- pilot-section:end -->", "Замер: 9876 мс. <!-- pilot-section:end -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_unmarked_negative_ms_script(self):
        mutated = self.script_text.replace("<!-- pilot-section:end -->", "Замер -999 мс. <!-- pilot-section:end -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_rtt_topology_correct(self):
        self.assertIn("+50 мс", self.html_text)
        self.assertNotIn("на канале к одному узлу", self.html_text)
        self.assertNotIn("на канале к одному узлу", self.script_text)

    def test_post_window_definition_correct(self):
        self.assertNotIn("успело примениться внутри окна", self.script_text)
        self.assertIn("окно: post", self.script_text)
        self.assertIn("клиентской отправки", self.script_text)

    def test_script_claim_value_only_with_adjacent_label(self):
        bodies = re.findall(r"<!-- (?:claim|meta):\S+? -->(.*?)<!-- /(?:claim|meta) -->", self.script_text, re.S)
        self.assertTrue(bodies)
        for body in bodies:
            self.assertRegex(body.strip(), r"^-?\d+(?:[.,]\d+)?(?: [А-Яа-яЁё%]+)?$")
        mutated = self.script_text.replace("[Fabric Raft · v1", "[Besu QBFT · v1", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_literature_value_outside_pilot_passes(self):
        mutated = self.script_text.replace(
            "без стендовых цифр.",
            "без стендовых цифр. В литературе ordering-only давала 2500 TPS.", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertEqual([], self.run_verify(script_text=mutated))

    def test_ullah_active_variant_rejected(self):
        mutated = self.html_text.replace(
            "Сравнивать TPS между работами нельзя.",
            "Ullah et al. не указали число узлов. Сравнивать TPS между работами нельзя.", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_deleted_slide_heading_rejected(self):
        lines = self.script_text.splitlines()
        idx1 = next(i for i, ln in enumerate(lines) if ln.startswith("### Слайд 1"))
        idx2 = next(i for i, ln in enumerate(lines) if ln.startswith("### Слайд 2"))
        end1 = re.search(r"–(\d{2}:\d{2})\)", lines[idx1]).group(1)
        end2 = re.search(r"–(\d{2}:\d{2})\)", lines[idx2]).group(1)
        lines[idx1] = lines[idx1].replace(end1, end2)
        del lines[idx2]
        mutated = "\n".join(lines) + "\n"
        self.assertFails(self.run_verify(script_text=mutated))

    def test_live_stage_scaling_css(self):
        self.assertIn("1280px", self.html_text)
        self.assertIn("720px", self.html_text)
        self.assertIn("scale", self.html_text)

    def test_unknown_unit_in_claim_tuple(self):
        mutated = self.script_text.replace(
            "v1:pilot:fabric-smartbft:4:2s:kill1:median:p95:ms:complete",
            "v1:pilot:fabric-smartbft:4:2s:kill1:median:p95:sec:complete", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_sources_audit_missing_row_rejected(self):
        lines = [ln for ln in self.audit_text.splitlines() if not ln.startswith("| B3 |")]
        mutated = "\n".join(lines) + "\n"
        errors = self.run_verify(audit_text=mutated)
        self.assertTrue(any("B3" in e for e in errors), errors)

    def test_sources_audit_unverified_word_rejected(self):
        mutated = self.audit_text.replace("verified", "unverified", 1)
        self.assertNotEqual(mutated, self.audit_text)
        errors = self.run_verify(audit_text=mutated)
        self.assertTrue(any("unverified" in e.lower() for e in errors), errors)

    def test_missing_audit_access_status_rejected(self):
        line = next(ln for ln in self.audit_text.splitlines() if ln.startswith("| B4 |"))
        prefix, _access, status, trailing = line.rsplit("|", 3)
        mutated = self.audit_text.replace(line, "|".join((prefix, " ", status, trailing)))
        errors = self.run_verify(audit_text=mutated)
        self.assertTrue(any("B4" in e and "access" in e for e in errors), errors)

    def test_skipped_repeat_cannot_supply_a_numeric_claim(self):
        raw = "v2:scale:avalanche-snow43:10:na:baseline:rep-1:applied_actions:actions:failed_0of2"
        with self.assertRaisesRegex(ValueError, "skipped_guard"):
            verify.lookup_value(load_bundle(), verify.parse_claim(raw))
        observed = "v2:quorum:besu-qbft:4:na:kill2:rep-1:applied_actions:actions:failed_0of2"
        self.assertEqual(320, verify.lookup_value(load_bundle(), verify.parse_claim(observed)))

    def test_missing_post_cohort_cannot_supply_an_observed_zero(self):
        raw = "v2:quorum:besu-qbft:4:na:kill2:rep-1:post_applied:actions:failed_0of2"
        with self.assertRaisesRegex(ValueError, "no timed post cohort"):
            verify.lookup_value(load_bundle(), verify.parse_claim(raw))
        observed = "v2:quorum:fabric-raft:4:200ms:kill2:rep-1:post_applied:actions:complete"
        self.assertEqual(69, verify.lookup_value(load_bundle(), verify.parse_claim(observed)))

    def test_removed_small_action_markers_rejected_in_speech_and_qa(self):
        marker = "<!-- claim:v2:quorum:besu-qbft:4:na:kill2:rep-1:applied_actions:actions:failed_0of2 -->320 действий<!-- /claim -->"
        self.assertEqual(2, self.script_text.count(marker))
        errors = self.run_verify(script_text=self.script_text.replace(marker, "9 действий"))
        self.assertEqual(2, sum("unmarked measured quantity '9 действий'" in e for e in errors), errors)

    def test_missing_engine_claims_rejected(self):
        mutant, count = re.subn(r'<span data-claim="[^"]*avalanche-[^"]*"[^>]*><span class="cap">[^<]*</span> <span class="val">[^<]*</span></span>',
                                '', self.html_text)
        self.assertEqual(3, count)
        errors = self.run_verify(html_text=mutant)
        self.assertTrue(any("no validated data-claim for Avalanche" in e for e in errors), errors)

    def test_missing_interior_title_rejected_with_unchanged_pdf(self):
        heading = "<h2>Отказ двух узлов: пауза высоты и дальнейший прогресс</h2>"
        self.assertIn(heading, self.html_text)
        errors = self.run_verify(html_text=self.html_text.replace(heading, "", 1))
        self.assertTrue(any("page 9" in e and "HTML title missing" in e for e in errors), errors)

    def test_interior_non_wide_pdf_page_rejected(self):
        pdf = ROOT / "docs" / "seminar" / "presentation.pdf"
        data = pdf.read_bytes()
        boxes = list(re.finditer(rb"/MediaBox \[0 0 960 540\]", data))
        self.assertEqual(14, len(boxes))
        page9 = boxes[8]
        mixed_pdf = self.tmp / "mixed.pdf"
        mixed_pdf.write_bytes(data[:page9.start()] + b"/MediaBox [0 0 960 720]" + data[page9.end():])
        self.assertEqual(pdf.stat().st_size, mixed_pdf.stat().st_size)
        errors = self.run_verify(pdf_path=mixed_pdf)
        self.assertTrue(any("page 9" in e and "not 16:9" in e for e in errors), errors)

    def test_pdf_phrase_token_boundary(self):
        page = verify._norm_text("значения 13.2 мс и 12.5 мс рядом")
        self.assertFalse(verify.claim_phrase_on_page("2.5 мс", page))
        self.assertTrue(verify.claim_phrase_on_page("12.5 мс", page))

    def test_pdf_compact_binding_not_masked_by_duplicate_value(self):
        raft_label = "Fabric Raft · v2 B · N4 · BT 200ms · kill2 · rep 1, post применено · 2/2"
        besu_label = "Besu QBFT · v2 B · N4 · BT — · kill2 · rep 1, post применено · 0/2 отказ"
        page = f"{raft_label}\n69 действий\n{besu_label}\n0 действий"
        self.assertTrue(verify.pdf_binding_on_page(raft_label, "69 действий", page))
        self.assertFalse(verify.pdf_binding_on_page(besu_label, "69 действий", page))
        self.assertTrue(verify.pdf_binding_on_page(besu_label, "0 действий", page))

    def test_pdf_binding_preserves_decimal_sign_and_count_boundary(self):
        label = "Besu QBFT · NetIO/действие · реестр"
        self.assertTrue(verify.pdf_binding_on_page(label, "37.67 КБ", label.replace("/", "/\n") + "\n37.67\nКБ"))
        self.assertFalse(verify.pdf_binding_on_page(label, "37.67 КБ", label + " 3.767 КБ"))
        self.assertFalse(verify.pdf_binding_on_page(label, "37.67 КБ", label + " -37.67 КБ"))
        self.assertFalse(verify.pdf_binding_on_page(label, "24", label + " 240"))
        self.assertFalse(verify.pdf_binding_on_page(label, "24", label + " 24.0"))
        self.assertFalse(verify.pdf_binding_on_page(label, "24", label + "24"))

    def test_guard_n7_coverage_cannot_be_keyed_as_global(self):
        raw = "v2:guard:all:7:na:all:census:n7_covered_cells:count:census"
        self.assertEqual(24, verify.lookup_value(load_bundle(), verify.parse_claim(raw), "meta"))
        with self.assertRaisesRegex(ValueError, "guard census identity mismatch"):
            verify.lookup_value(load_bundle(), verify.parse_claim(raw.replace(":7:", ":0:")), "meta")

    def test_reused_raft_batch_mismatch_rejected(self):
        raw = "v2:scale:fabric-raft:4:2s:rtt50:median:net_kb_action:kb:complete"
        with self.assertRaises(ValueError) as ctx:
            verify.lookup_value(load_bundle(), verify.parse_claim(raw), "claim")
        self.assertIn("batch", str(ctx.exception).lower())
        self.assertIn("200ms", str(ctx.exception))

    def test_reused_raft_valid_batch_accepted(self):
        raw = "v2:scale:fabric-raft:4:200ms:rtt50:median:net_kb_action:kb:complete"
        value = verify.lookup_value(load_bundle(), verify.parse_claim(raw), "claim")
        self.assertAlmostEqual(43.11805555555556, value, places=9)

    def test_mech_census_identity_mismatch_rejected(self):
        raw = "v1:mech:fabric-raft:7:200ms:baseline:census:failures_total:count:census"
        with self.assertRaises(ValueError) as ctx:
            verify.lookup_value(load_bundle(), verify.parse_claim(raw), "meta")
        self.assertIn("kill1", str(ctx.exception))

    def test_unsupported_selector_rejected(self):
        with self.assertRaises(ValueError) as ctx:
            verify.parse_claim("v1:pilot:fabric-raft:4:2s:rtt50:mean:p95:ms:partial_2of3")
        self.assertIn("unsupported selector", str(ctx.exception))

    def test_h1_replaced_by_h2_rejected(self):
        mutated = self.html_text.replace("<h1>Выбор", "<h2>Выбор", 1)
        mutated = mutated.replace("</h1>", "</h2>", 1)
        self.assertNotEqual(mutated, self.html_text)
        errors = self.run_verify(html_text=mutated)
        self.assertFails(errors)
        self.assertTrue(any("<h1>" in e for e in errors), errors)

    def test_note_line_with_claim_marker_rejected(self):
        mutated = self.script_text.replace(
            "<!-- pilot-section:end -->",
            "<!-- pilot-section:end -->\n> Заметка докладчику: <!-- claim:v1:pilot:fabric-raft:4:2s:baseline:median:p95:ms:complete -->2012 мс<!-- /claim -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        errors = self.run_verify(script_text=mutated)
        self.assertTrue(any("note line" in e for e in errors), errors)

    def test_stale_pdf_slide9_rejected(self):
        chromium = "/usr/lib/chromium/chromium"
        if not Path(chromium).exists():
            chromium = shutil.which("chromium") or shutil.which("google-chrome-stable") or ""
        if not chromium:
            self.skipTest("local Chromium not available for stale-PDF render")
        stale_html = self.html_text.replace("69 действий</span>", "70 действий</span>", 1)
        self.assertNotEqual(stale_html, self.html_text)
        stale_html_path = self.tmp / "stale.html"
        stale_pdf = self.tmp / "stale.pdf"
        stale_html_path.write_text(stale_html, encoding="utf-8")
        profile_dir = self.tmp / "chromium-profile"
        cmd = [chromium, "--headless", "--disable-gpu", "--hide-scrollbars", "--no-pdf-header-footer",
               "--disable-background-networking", f"--user-data-dir={profile_dir}",
               f"--print-to-pdf={stale_pdf}", stale_html_path.as_uri()]
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
        self.assertEqual(0, proc.returncode, proc.stderr[-2000:])
        self.assertTrue(stale_pdf.exists())
        info = subprocess.run(["pdfinfo", str(stale_pdf)], capture_output=True, text=True, timeout=60)
        self.assertEqual(0, info.returncode, info.stderr)
        self.assertIn("Pages:           14", info.stdout)
        dimensions = re.search(r"(?m)^Page size:\s+(\d+(?:\.\d+)?) x (\d+(?:\.\d+)?) pts", info.stdout)
        self.assertIsNotNone(dimensions)
        width, height = (float(value) for value in dimensions.groups())
        self.assertAlmostEqual(16 / 9, width / height, places=3)
        self.assertLess(stale_pdf.stat().st_size, 460800)

        def page1_text(pdf):
            out = subprocess.run(["pdftotext", "-raw", "-f", "1", "-l", "1", str(pdf), "-"],
                                 capture_output=True, text=True, timeout=60)
            self.assertEqual(0, out.returncode, out.stderr)
            return out.stdout
        self.assertEqual(page1_text(ROOT / "docs" / "seminar" / "presentation.pdf"), page1_text(stale_pdf))
        errors = self.run_verify(pdf_path=stale_pdf)
        self.assertFails(errors)
        self.assertTrue(any("presentation.pdf page 9" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()

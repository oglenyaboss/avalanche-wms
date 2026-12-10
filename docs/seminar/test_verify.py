import json
import re
import shutil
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


class VerifyMutationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="seminar-verify-"))
        self.addCleanup(lambda: shutil.rmtree(self.tmp, ignore_errors=True))
        self.html_text = HTML.read_text(encoding="utf-8")
        self.script_text = SCRIPT.read_text(encoding="utf-8")

    def run_verify(self, html_text=None, script_text=None, summary_path=None):
        h = self.tmp / "presentation.html"
        s = self.tmp / "speaker-script.md"
        h.write_text(self.html_text if html_text is None else html_text, encoding="utf-8")
        s.write_text(self.script_text if script_text is None else script_text, encoding="utf-8")
        return verify.verify(h, s, summary_path or SUMMARY)

    def assertFails(self, errors):
        self.assertTrue(errors, "expected verifier to reject mutated copy")

    def test_clean_files_pass(self):
        self.assertEqual([], self.run_verify())

    def test_swap_visible_labels_only(self):
        mutated = self.html_text.replace(
            '<b class="clab">Besu QBFT · baseline · submit→observe p95, медиана повторов (мс)</b> 921 мс',
            '<b class="clab">Snowman snow32 · baseline · submit→observe p95, медиана повторов (мс)</b> 921 мс',
            1,
        )
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_change_visible_unit_only(self):
        mutated = self.html_text.replace("921 мс</span>", "921 ms</span>", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_swap_profile_and_label_metadata_keeping_value(self):
        mutated = self.html_text.replace(
            'data-claim="besu-qbft:baseline:submit_to_observe_p95:ms:pilot"',
            'data-claim="avalanche-snow32:baseline:submit_to_observe_p95:ms:pilot"', 1)
        mutated = mutated.replace(
            'data-label="Besu QBFT · baseline · submit→observe p95, медиана повторов (мс)"',
            'data-label="Snowman snow32 · baseline · submit→observe p95, медиана повторов (мс)"', 1)
        mutated = mutated.replace(
            '<b class="clab">Besu QBFT · baseline · submit→observe p95, медиана повторов (мс)</b> 921 мс',
            '<b class="clab">Snowman snow32 · baseline · submit→observe p95, медиана повторов (мс)</b> 921 мс', 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_remove_claim_marker_html_keeping_number(self):
        mutated, n = re.subn(r'<span data-claim="[^"]*"[^>]*>.*?</span>', "4440 мс", self.html_text, count=1)
        self.assertEqual(1, n)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_remove_claim_marker_script_keeping_number(self):
        mutated, n = re.subn(r"<!-- claim:.*?-->.*?<!-- /claim -->", "4440 ms", self.script_text, count=1, flags=re.S)
        self.assertEqual(1, n)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_change_digit_only_in_script_claim(self):
        mutated = self.script_text.replace("4440 мс<!-- /claim -->", "4441 мс<!-- /claim -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_fabric_pilot_number_when_not_ready(self):
        mutated = self.html_text.replace(
            "Fabric в пилот не вошёл как числовое сравнение",
            "Fabric pilot 2012 ms в пилот не вошёл как числовое сравнение", 1)
        # wording in slide 8 differs; fall back to generic insertion into a pilot slide
        if mutated == self.html_text:
            mutated = self.html_text.replace("Порог здоровья наблюдателя", "Fabric pilot 2012 ms. Порог здоровья наблюдателя", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_fabric_claim_when_not_ready(self):
        mutated = self.html_text.replace(
            'data-claim="besu-qbft:baseline:submit_to_observe_p95:ms:pilot"',
            'data-claim="fabric-raft:baseline:submit_to_observe_p95:ms:pilot"', 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_forbidden_doi(self):
        mutated = self.html_text.replace("</ol>", "<li>DOI: 10.5555/296806.296824</li></ol>", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_false_joint_qbft_attribution(self):
        mutated = self.html_text.replace("Saltini Roberto", "Saltini & Hyland-Wood", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_external_img_instead_of_inline_svg(self):
        mutated, n = re.subn(r'<svg[^>]*data-chart="kill1-stall-drain-evm"[^>]*>.*?</svg>',
                             '<img src="https://example.invalid/chart.svg">', self.html_text, count=1, flags=re.S)
        self.assertEqual(1, n)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_timing_out_of_range(self):
        mutated = re.sub(r"(### Слайд 14[^\n]*?–)13:30", r"\g<1>15:30", self.script_text, count=1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_chart_tampering(self):
        mutated = self.html_text.replace("8602", "8603", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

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
            "<!-- pilot-section:end -->\nНаш пилот дал 9821 ms.\n", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_pilot_slide_without_data_source_fails(self):
        mutated = self.html_text.replace(
            '<section class="slide" data-source="pilot"><div class="kicker">[пилот] Постановка</div>',
            '<section class="slide"><div class="kicker">[пилот] Постановка</div>', 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_pilot_slide_without_visible_label_fails(self):
        mutated = self.html_text.replace("[пилот] Постановка", "Постановка", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_removed_script_pilot_markers_around_claims_fails(self):
        mutated = self.script_text.replace("<!-- pilot-section:start -->\nПервый результат", "Первый результат", 1)
        mutated = mutated.replace("<!-- pilot-section:end -->\n\n### Слайд 10", "\n\n### Слайд 10", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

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
            if pair["profile"] == "besu-qbft" and pair["mode"] == "kill1":
                pair["drain_sec"]["median"] = 0.25
        mutated_summary = self.tmp / "summary.json"
        mutated_summary.write_text(json.dumps(summary), encoding="utf-8")
        html = self.html_text.replace("0.031 с", "0.25 с")
        script = self.script_text.replace("0.031 с", "0.25 с")
        errors = self.run_verify(html_text=html, script_text=script, summary_path=mutated_summary)
        self.assertTrue(any("regenerate pilot chart projections" in e for e in errors), errors)

    def test_fabric_alias_raft_p95_html(self):
        mutated = self.html_text.replace("Порог здоровья наблюдателя", "Raft p95: 200 мс. Порог здоровья наблюдателя", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_fabric_alias_smartbft_p95_script(self):
        mutated = self.script_text.replace("<!-- pilot-section:end -->", "SmartBFT p95: 200 мс. <!-- pilot-section:end -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_unmarked_zero_tps_html(self):
        mutated = self.html_text.replace("Порог здоровья наблюдателя", "Замер 0 TPS. Порог здоровья наблюдателя", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_unmarked_glued_tps_script(self):
        mutated = self.script_text.replace("<!-- pilot-section:end -->", "Замер 987TPS. <!-- pilot-section:end -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_unmarked_negative_ms_script(self):
        mutated = self.script_text.replace("<!-- pilot-section:end -->", "Замер -999 мс. <!-- pilot-section:end -->", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_rtt_topology_correct(self):
        for text in (self.html_text, self.script_text):
            self.assertIn("+25 мс", text)
            self.assertIn("+200 мс", text)
        self.assertNotIn("на канале к одному узлу", self.html_text)
        self.assertNotIn("на канале к одному узлу", self.script_text)

    def test_drain_definition_correct(self):
        self.assertNotIn("успело примениться внутри окна", self.script_text)
        self.assertIn("после конца окна", self.script_text)

    def test_slide13_pilot_conclusion_covered_html(self):
        mutated = self.html_text.replace("Вывод по эмпирическим результатам пилота:", "Вывод по эмпирическим результатам пилота: Замер: 9876 мс.", 1)
        self.assertNotEqual(mutated, self.html_text)
        self.assertFails(self.run_verify(html_text=mutated))

    def test_slide13_pilot_conclusion_covered_script(self):
        mutated = self.script_text.replace("при потере одного узла из четырёх протоколы расходятся", "Замер: 9876 мс. При потере одного узла из четырёх протоколы расходятся", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_script_claim_value_only_with_adjacent_label(self):
        bodies = re.findall(r"<!-- claim:\S+? -->(.*?)<!-- /claim -->", self.script_text, re.S)
        self.assertTrue(bodies)
        for body in bodies:
            self.assertRegex(body.strip(), r"^-?\d+(?:[.,]\d+)? (мс|с)$")
        mutated = self.script_text.replace(
            "Для Snowman snow32 в kill1 медиана максимальной паузы —",
            "Для Besu QBFT в kill1 медиана максимальной паузы —", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))

    def test_literature_value_outside_pilot_passes(self):
        mutated = self.script_text.replace("шестьдесят миллисекунд у SmartBFT", "60 мс у SmartBFT", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertEqual([], self.run_verify(script_text=mutated))

    def test_ullah_active_variant_rejected(self):
        mutated = self.html_text.replace("В работе указано 100 валидаторов", "Ullah et al. не указали число узлов", 1)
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
        self.assertIn("scale", self.html_text)
        self.assertIn("720px", self.html_text)

    def test_snow_source_drift_fails(self):
        drifted = self.tmp / "snow-kill1-height.svg"
        src = Path(verify.SNOW_SOURCE).read_text(encoding="utf-8")
        self.assertIn("180.845", src)
        drifted.write_text(src.replace("180.845", "180.846", 1), encoding="utf-8")
        with mock.patch.object(verify, "SNOW_SOURCE", drifted):
            errors = self.run_verify()
        self.assertTrue(any("snow-kill1-height" in e for e in errors), errors)

    def test_snow_source_missing_fails(self):
        with mock.patch.object(verify, "SNOW_SOURCE", self.tmp / "no-such-snow.svg"):
            errors = self.run_verify()
        self.assertTrue(any("snow chart source unavailable" in e for e in errors), errors)

    def test_snow_source_footer_anchor_altered_fails(self):
        drifted = self.tmp / "snow-kill1-height.svg"
        src = Path(verify.SNOW_SOURCE).read_text(encoding="utf-8")
        drifted.write_text(src.replace("Predictions #86", "Predictions #87", 1), encoding="utf-8")
        with mock.patch.object(verify, "SNOW_SOURCE", drifted):
            errors = self.run_verify()
        self.assertTrue(any("source altered" in e for e in errors), errors)

    def test_unknown_unit_in_claim_tuple(self):
        mutated = self.script_text.replace(
            "besu-qbft:baseline:submit_to_observe_p95:ms:pilot",
            "besu-qbft:baseline:submit_to_observe_p95:sec:pilot", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))


if __name__ == "__main__":
    unittest.main()

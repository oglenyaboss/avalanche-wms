import re
import shutil
import sys
import tempfile
import unittest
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

    def run_verify(self, html_text=None, script_text=None):
        h = self.tmp / "presentation.html"
        s = self.tmp / "speaker-script.md"
        h.write_text(self.html_text if html_text is None else html_text, encoding="utf-8")
        s.write_text(self.script_text if script_text is None else script_text, encoding="utf-8")
        return verify.verify(h, s, SUMMARY)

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

    def test_unknown_unit_in_claim_tuple(self):
        mutated = self.script_text.replace(
            "besu-qbft:baseline:submit_to_observe_p95:ms:pilot",
            "besu-qbft:baseline:submit_to_observe_p95:sec:pilot", 1)
        self.assertNotEqual(mutated, self.script_text)
        self.assertFails(self.run_verify(script_text=mutated))


if __name__ == "__main__":
    unittest.main()

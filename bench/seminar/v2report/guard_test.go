package v2report

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestR1GuardBuiltinResultsAndRoot(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	candidates := builtinV1ResultsCandidates()
	if len(candidates) == 0 {
		t.Fatal("no builtin v1 candidates")
	}
	builtin, err := canonicalPath(candidates[0])
	if err != nil {
		t.Fatal(err)
	}
	_, builtinSummaryBeforeErr := os.Stat(filepath.Join(builtin, "summary-v2.json"))
	hadSummary := builtinSummaryBeforeErr == nil
	cases := map[string]string{
		"builtin-equal":      builtin,
		"builtin-subdir":     filepath.Join(builtin, "evil-sub"),
		"builtin-ancestor":   filepath.Dir(builtin),
		"root":               string(filepath.Separator),
		"v1-ancestor-of-alt": filepath.Dir(v1Dir),
	}
	for name, out := range cases {
		err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out})
		if err == nil {
			t.Fatalf("%s: out=%q must be rejected", name, out)
		}
	}
	// Zero writes into the builtin tree.
	if _, serr := os.Stat(filepath.Join(builtin, "summary-v2.json")); serr == nil && !hadSummary {
		t.Fatal("wrote summary-v2.json into builtin results tree")
	}
	if _, serr := os.Stat(filepath.Join(builtin, "evil-sub")); serr == nil {
		t.Fatal("created directory inside builtin results tree")
	}
}

func TestR1GuardChartsSymlinkZeroWrites(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	out := filepath.Join(t.TempDir(), "out")
	if err := os.MkdirAll(out, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(v1Dir, filepath.Join(out, "charts")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out})
	if err == nil {
		t.Fatal("out/charts symlink into protected v1 tree must be rejected")
	}
	if _, serr := os.Stat(filepath.Join(out, "summary-v2.json")); serr == nil {
		t.Fatal("preflight failure must happen before any file write")
	}
	if _, serr := os.Stat(filepath.Join(v1Dir, "summary-v2.json")); serr == nil {
		t.Fatal("wrote through charts symlink into v1 tree")
	}
}

func TestR1GuardPredictableTmpSymlinkSentinel(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	root := t.TempDir()
	out := filepath.Join(root, "out")
	if err := os.MkdirAll(out, 0o755); err != nil {
		t.Fatal(err)
	}
	sentinelTmp := filepath.Join(root, "sentinel-tmp.txt")
	sentinelDest := filepath.Join(root, "sentinel-dest.txt")
	for _, s := range []string{sentinelTmp, sentinelDest} {
		if err := os.WriteFile(s, []byte("sentinel"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(sentinelTmp, filepath.Join(out, "summary-v2.json.tmp")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	if err := os.Symlink(sentinelDest, filepath.Join(out, "summary-v2.json")); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{sentinelTmp, sentinelDest} {
		data, err := os.ReadFile(s)
		if err != nil {
			t.Fatal(err)
		}
		if string(data) != "sentinel" {
			t.Fatalf("sentinel %s overwritten: %q", s, data)
		}
	}
	info, err := os.Lstat(filepath.Join(out, "summary-v2.json"))
	if err != nil {
		t.Fatal(err)
	}
	if info.Mode()&os.ModeSymlink != 0 {
		t.Fatal("summary-v2.json must be a regular file after atomic rename (link replaced)")
	}
	if strings.Contains(string(mustRead(t, filepath.Join(out, "summary-v2.json"))), "sentinel") {
		t.Fatal("summary contains sentinel content")
	}
}

func mustRead(t *testing.T, path string) []byte {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

func TestR1GuardCanonicalErrorSymlinkLoop(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	root := t.TempDir()
	a := filepath.Join(root, "loop-a")
	b := filepath.Join(root, "loop-b")
	if err := os.Symlink(b, a); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	if err := os.Symlink(a, b); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: filepath.Join(a, "sub")})
	if err == nil {
		t.Fatal("canonicalization failure (symlink loop) must fail closed")
	}
}

func TestR1GuardDeepNonexistentSuffixThroughSymlink(t *testing.T) {
	v2Dir, v1Dir := buildV2Fixture(t)
	linkRoot := t.TempDir()
	link := filepath.Join(linkRoot, "link")
	if err := os.Symlink(v1Dir, link); err != nil {
		t.Skipf("symlink unavailable: %v", err)
	}
	out := filepath.Join(link, "new", "deep", "charts")
	if err := Run(Options{V1ResultsDir: v1Dir, V2Dir: v2Dir, OutDir: out}); err == nil {
		t.Fatal("deep nonexistent suffix through symlinked ancestor must be rejected")
	}
	if _, err := os.Stat(filepath.Join(v1Dir, "new")); err == nil {
		t.Fatal("created dirs inside protected tree")
	}
}

package runtime

import "testing"

func seqRand(vals ...int) func(int) int {
	i := 0
	return func(n int) int {
		v := vals[i%len(vals)]
		i++
		if v >= n {
			v %= n
		}
		return v
	}
}

func TestChooseBenchPrefixSkipsOverlaps(t *testing.T) {
	existing := []ExistingNetwork{
		{Name: "foreign-bridge", Project: "", Subnets: []string{"172.28.0.0/16"}},
		{Name: "other", Project: "other-proj", Subnets: []string{"172.30.120.0/24"}},
	}
	// First candidate 172.28.5 overlaps the foreign /16 → must skip to 172.30.121.
	got, err := ChooseBenchPrefix(existing, "sem119-bench", "sem119", "", seqRand(12, 5, 14, 121))
	if err != nil {
		t.Fatal(err)
	}
	if got != "172.30.121" {
		t.Fatalf("prefix=%s want 172.30.121 (first candidate overlapped foreign /16)", got)
	}
}

func TestChooseBenchPrefixOverrideAndOwnReuse(t *testing.T) {
	existing := []ExistingNetwork{
		{Name: "sem119-bench", Project: "sem119", Subnets: []string{"172.29.7.0/24"}},
		{Name: "foreign", Subnets: []string{"172.31.0.0/16"}},
	}
	// Own labelled network subnet is reused when no override.
	got, err := ChooseBenchPrefix(existing, "sem119-bench", "sem119", "", seqRand(0, 0))
	if err != nil {
		t.Fatal(err)
	}
	if got != "172.29.7" {
		t.Fatalf("own reuse prefix=%s want 172.29.7", got)
	}
	// Override overlapping a foreign network is rejected, never stolen.
	if _, err := ChooseBenchPrefix(existing, "sem119-bench", "sem119", "172.31.9", seqRand(0, 0)); err == nil {
		t.Fatal("overlapping override must fail")
	}
	// Override free prefix wins over own reuse.
	got, err = ChooseBenchPrefix(existing, "sem119-bench", "sem119", "172.27.44", seqRand(0, 0))
	if err != nil || got != "172.27.44" {
		t.Fatalf("override prefix=%s err=%v want 172.27.44", got, err)
	}
	// Malformed override rejected.
	if _, err := ChooseBenchPrefix(existing, "sem119-bench", "sem119", "999.1.1", seqRand(0, 0)); err == nil {
		t.Fatal("malformed override must fail")
	}
}

func TestNodeIPsForPrefix(t *testing.T) {
	ips := NodeIPsForPrefix("172.27.44")
	if ips["val1"] != "172.27.44.11" || ips["obs1"] != "172.27.44.15" {
		t.Fatalf("ips=%v", ips)
	}
}

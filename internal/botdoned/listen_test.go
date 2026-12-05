package botdoned

import "testing"

func TestDirectListenAndLegacyLoopback(t *testing.T) {
	for input, want := range map[string]string{
		"127.0.0.1:0":       "0.0.0.0:0",
		"127.0.0.1:43549":   "0.0.0.0:43549",
		"[::1]:9443":        "[::]:9443",
		"192.168.1.10:9443": "192.168.1.10:9443",
		"0.0.0.0:0":         "0.0.0.0:0",
	} {
		if got := directListen(input); got != want {
			t.Errorf("%s: got %s want %s", input, got, want)
		}
	}
	c, e := loadConfig(t.TempDir())
	if e != nil {
		t.Fatal(e)
	}
	if c.Listen != "0.0.0.0:0" {
		t.Fatal(c.Listen)
	}
}

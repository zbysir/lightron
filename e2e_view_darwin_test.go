package lightron

import (
	"encoding/json"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// TestE2EView opens a view in a profile of its own over the app's window and checks where it goes, that its page
// is driven over the protocol, its popups come to OnPopup, and it hides and closes. Opens windows for a few
// seconds. LIGHTRON_E2E=1 go test -run E2EView -v .
func TestE2EView(t *testing.T) {
	if os.Getenv("LIGHTRON_E2E") == "" {
		t.Skip("set LIGHTRON_E2E=1 (opens windows on this Mac's Chrome)")
	}
	dir := t.TempDir()
	profileName := "e2e-view"
	page := `<!doctype html><title>host</title><body style="margin:0"><div id=box style="position:fixed;left:300px;top:40px;width:420px;height:300px;background:#ccc"></div>`
	results := map[string]string{}
	done := make(chan struct{})
	var runErr error
	go func() {
		defer close(done)
		runErr = Run(Options{
			Name: "Lightron E2E View", ID: "dev.lightron.e2eview", DataDir: dir,
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				_, _ = io.WriteString(w, page)
			}),
			Window: WindowOptions{Width: 900, Height: 600},
			Logf:   t.Logf,
			OnReady: func(a *App) {
				defer a.Quit()
				var w *Window
				for i := 0; i < 300 && w == nil; i++ {
					if ws := a.Windows(); len(ws) > 0 {
						w = ws[0]
					}
					time.Sleep(100 * time.Millisecond)
				}
				if w == nil {
					results["window"] = "none"
					return
				}
				time.Sleep(time.Second)
				events := make(chan string, 100)
				popups := make(chan string, 4)
				closed := make(chan struct{})
				v, err := a.OpenView(ViewOptions{Profile: profileName, URL: "https://example.com/",
					OnEvent: func(method string, _ json.RawMessage) {
						select {
						case events <- method:
						default:
						}
					},
					OnPopup: func(u string) { popups <- u },
					OnClose: func() { close(closed) },
				})
				if err != nil {
					results["open"] = err.Error()
					return
				}
				results["open"] = "ok"
				_, _ = v.Call("Page.enable", nil)
				for i := 0; i < 50; i++ {
					r, _ := v.Call("Runtime.evaluate", map[string]any{"expression": "location.href", "returnByValue": true})
					if strings.Contains(string(r), "example.com") {
						results["navigated"] = "true"
						break
					}
					time.Sleep(100 * time.Millisecond)
				}
				_, _ = v.Call("Runtime.evaluate", map[string]any{"expression": `document.cookie = "lightrone2e=kept; max-age=86400; path=/"`})
				results["data dir"] = a.BrowserDataDir()
				if err := v.Place(w, 300, 40, 420, 300, 2); err != nil {
					results["place"] = err.Error()
				} else {
					results["place"] = "ok"
				}
				time.Sleep(300 * time.Millisecond)
				// clicks in a hole go to the app's window: the view's window lets the mouse through there, and only there
				m := a.engine().(*mac)
				through := func(x, y float64) string {
					_, _ = m.menu.request(map[string]any{"view": "probe", "id": v.id, "x": x, "y": y, "dpr": 2.0})
					time.Sleep(400 * time.Millisecond)
					r, _ := m.menu.request(map[string]any{"view": "through", "id": v.id})
					return itoa(map[bool]int64{true: 1, false: 0}[r.OK])
				}
				if err := v.Mask([][5]float64{{100, 100, 100, 80, 8}}, 2); err != nil {
					results["mask"] = err.Error()
				}
				results["through in hole"] = through(150, 140)
				results["through outside"] = through(20, 20)
				_ = v.Mask(nil, 2)
				results["through after unmask"] = through(150, 140)
				// the view's window: 420 x 300 at the box's place
				hb, _ := a.Call("Browser.getWindowForTarget", map[string]any{"targetId": w.ID()})
				vb, _ := a.Call("Browser.getWindowForTarget", map[string]any{"targetId": v.TargetID()})
				var h, vv struct {
					Bounds struct{ Left, Top, Width, Height int }
				}
				_ = json.Unmarshal(hb, &h)
				_ = json.Unmarshal(vb, &vv)
				results["view size"] = itoa(int64(vv.Bounds.Width)) + "x" + itoa(int64(vv.Bounds.Height))
				results["view left offset"] = itoa(int64(vv.Bounds.Left - h.Bounds.Left))
				// popups go to OnPopup
				_, _ = v.Call("Runtime.evaluate", map[string]any{"expression": `(() => { const a = document.createElement("a"); a.id = "pop"; a.href = "https://example.org/popped"; a.target = "_blank"; document.body.append(a); a.click() })()`, "userGesture": true})
				select {
				case u := <-popups:
					results["popup"] = u
				case <-time.After(5 * time.Second):
					results["popup"] = "none"
				}
				n := len(events)
				results["events"] = itoa(int64(n))
				if err := v.Hide(); err != nil {
					results["hide"] = err.Error()
				} else {
					results["hide"] = "ok"
				}
				// out of sight but still painting: a screencast elsewhere keeps getting frames
				time.Sleep(500 * time.Millisecond)
				if r, err := v.Call("Runtime.evaluate", map[string]any{"expression": "document.visibilityState", "returnByValue": true}); err == nil {
					results["hidden page"] = string(r)
				}
				v.Close()
				select {
				case <-closed:
					results["closed"] = "true"
				case <-time.After(5 * time.Second):
					results["closed"] = "false"
				}
				// the cookies reach the disk (a linked-in profile kept them in memory: its network service is sandboxed
				// to the user data directory)
				_, _ = v.Call("Network.enable", nil)
				time.Sleep(200 * time.Millisecond)
				if ents, _ := os.ReadDir(filepath.Join(a.BrowserDataDir(), profileName)); len(ents) > 0 {
					results["profile used"] = "true"
				}
			},
		})
	}()
	select {
	case <-done:
	case <-time.After(90 * time.Second):
		t.Fatal("Run didn't return")
	}
	if runErr != nil {
		t.Fatalf("Run: %v", runErr)
	}
	t.Logf("results: %v", results)
	// The cookie is on disk once the browser has quit: the profile's cookie store is a real file in the user data
	// directory, not in memory
	out, err := exec.Command("sqlite3", "file:"+filepath.Join(results["data dir"], profileName, "Cookies")+"?immutable=1",
		"select host_key from cookies where name='lightrone2e'").CombinedOutput()
	results["cookie on disk"] = strings.TrimSpace(string(out))

	if err != nil || results["cookie on disk"] == "" {
		t.Errorf("the view's cookie didn't reach the disk: %v %s", err, out)
	}
	want := map[string]string{"open": "ok", "navigated": "true", "place": "ok", "hide": "ok", "closed": "true", "profile used": "true",
		"view size": "420x300", "view left offset": "300",
		"through in hole": "1", "through outside": "0", "through after unmask": "0"}
	for k, v := range want {
		if results[k] != v {
			t.Errorf("%s = %s, want %s", k, results[k], v)
		}
	}
	if !strings.HasSuffix(results["popup"], "/popped") {
		t.Errorf("popup = %s, want …/popped", results["popup"])
	}
	if !strings.Contains(results["hidden page"], `"visible"`) {
		t.Errorf("a hidden view's page = %s, want still visible to the browser", results["hidden page"])
	}
	if results["events"] == "0" {
		t.Error("no events from the view's page")
	}
}

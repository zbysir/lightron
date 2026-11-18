package lightron

import (
	"encoding/json"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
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
			// as an app with views a phone watches runs it (Gerdr): a covered or transparent window keeps painting
			BrowserArgs: []string{"--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding", "--disable-background-timer-throttling"},
			Logf:        t.Logf,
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
				frames := make(chan struct{}, 10000)
				popups := make(chan string, 4)
				closed := make(chan struct{})
				var vref *View
				v, err := a.OpenView(ViewOptions{Profile: profileName, URL: "https://example.com/",
					OnEvent: func(method string, params json.RawMessage) {
						if method == "Page.screencastFrame" {
							var p struct {
								SessionID int `json:"sessionId"`
							}
							_ = json.Unmarshal(params, &p)
							frames <- struct{}{}
							go func() { _, _ = vref.Call("Page.screencastFrameAck", map[string]any{"sessionId": p.SessionID}) }()
						}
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
				vref = v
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
				// a click in the view leaves the app's window looking active (it stays main, keeps its key look)
				_, _ = m.menu.request(map[string]any{"view": "keystate", "id": v.id, "make": true})
				time.Sleep(500 * time.Millisecond)
				if r, err := m.menu.request(map[string]any{"view": "keystate", "id": v.id}); err == nil {
					results["key state"] = string(r.Raw)
				}
				// made key without a press in it (the app reactivated): the keys go back to the app's window
				_, _ = m.menu.request(map[string]any{"view": "keystate", "id": v.id, "steal": true})
				time.Sleep(400 * time.Millisecond)
				if r, err := m.menu.request(map[string]any{"view": "keystate", "id": v.id}); err == nil {
					results["key after steal"] = r.Raw
				}
				_, _ = m.menu.request(map[string]any{"view": "keystate", "id": v.id, "make": true})
				time.Sleep(400 * time.Millisecond)
				// then a press on the app's window gives it the keys back (its inputs take focus again)
				_, _ = m.menu.request(map[string]any{"view": "clickhost", "id": v.id})
				time.Sleep(500 * time.Millisecond)
				if r, err := m.menu.request(map[string]any{"view": "keystate", "id": v.id}); err == nil {
					results["key after app click"] = r.Raw
				}
				// a second app window: a press in the view on the first one keeps the first in front (seen: the other
				// window came forward)
				_ = a.NewWindow("/")
				for i := 0; i < 50 && len(a.Windows()) < 2; i++ {
					time.Sleep(100 * time.Millisecond)
				}
				time.Sleep(800 * time.Millisecond)
				if r, err := m.menu.request(map[string]any{"view": "order", "id": v.id}); err == nil {
					results["order with two"] = r.Raw
				}
				// the second window at the first one's bounds, and the windows looked up again: the view still goes on the
				// first (by its bounds alone it went on the newest)
				var first struct {
					Host int `json:"host"`
				}
				_ = json.Unmarshal([]byte(results["order with two"]), &first)
				if ws := a.Windows(); len(ws) > 1 {
					b2 := ws[len(ws)-1]
					if b2.ID() == w.ID() {
						b2 = ws[0]
					}
					hb, _ := a.Call("Browser.getWindowForTarget", map[string]any{"targetId": w.ID()})
					wb, _ := a.Call("Browser.getWindowForTarget", map[string]any{"targetId": b2.ID()})
					var h1, h2 struct {
						WindowID int `json:"windowId"`
						Bounds   map[string]any
					}
					_ = json.Unmarshal(hb, &h1)
					_ = json.Unmarshal(wb, &h2)
					delete(h1.Bounds, "windowState")
					_, _ = a.Call("Browser.setWindowBounds", map[string]any{"windowId": h2.WindowID, "bounds": h1.Bounds})
					time.Sleep(300 * time.Millisecond)
					_, _ = m.menu.request(map[string]any{"view": "forgethosts", "id": v.id})
					if err := v.Place(w, 300, 40, 420, 300, 2); err != nil {
						results["same bounds place"] = err.Error()
					}
					r, _ := m.menu.request(map[string]any{"view": "order", "id": v.id})
					var after struct {
						Host int `json:"host"`
					}
					_ = json.Unmarshal([]byte(r.Raw), &after)
					results["same bounds host"] = map[bool]string{true: "first", false: "other"}[after.Host == first.Host && first.Host != 0]
					hb2, _ := a.Call("Browser.getWindowForTarget", map[string]any{"targetId": w.ID()})
					var h3 struct{ Bounds map[string]any }
					_ = json.Unmarshal(hb2, &h3)
					results["same bounds height back"] = map[bool]string{true: "yes", false: "no"}[h3.Bounds["height"] == h1.Bounds["height"]]
					if r, err := w.Call("Runtime.evaluate", map[string]any{"expression": "document.title", "returnByValue": true}); err == nil {
						results["same bounds title back"] = string(r)
					}
				}
				_, _ = m.menu.request(map[string]any{"view": "clickview", "id": v.id})
				time.Sleep(1200 * time.Millisecond)
				if r, err := m.menu.request(map[string]any{"view": "order", "id": v.id}); err == nil {
					results["order after view click"] = r.Raw
				}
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
				_, _ = v.Call("Runtime.evaluate", map[string]any{"expression": `setInterval(() => { document.body.style.background = "hsl(" + (Date.now() / 10 % 360) + ",70%,70%)" }, 30)`})
				n0 := len(frames)
				_, _ = v.Call("Page.startScreencast", map[string]any{"format": "jpeg", "quality": 50})
				time.Sleep(2 * time.Second)
				results["hidden frames"] = itoa(int64(len(frames) - n0))
				// a click from the protocol (a phone driving it) still lands while the view is hidden
				_, _ = v.Call("Runtime.evaluate", map[string]any{"expression": `(() => { const b = document.createElement("button"); b.id = "clk"; b.textContent = "x"; b.style = "position:fixed;left:10px;top:10px;width:100px;height:50px;z-index:99999"; b.onclick = () => b.dataset.n = +(b.dataset.n || 0) + 1; document.body.append(b) })()`})
				for _, typ := range []string{"mousePressed", "mouseReleased"} {
					_, _ = v.Call("Input.dispatchMouseEvent", map[string]any{"type": typ, "x": 50, "y": 30, "button": "left", "buttons": 1, "clickCount": 1})
				}
				time.Sleep(300 * time.Millisecond)
				if r, err := v.Call("Runtime.evaluate", map[string]any{"expression": `document.getElementById("clk").dataset.n || "0"`, "returnByValue": true}); err == nil {
					results["hidden click"] = string(r)
				}
				// the app's window minimized (macOS takes its children off screen first), then the view hidden as the
				// app's page does once it notices
				_ = v.Place(w, 300, 40, 420, 300, 2)
				time.Sleep(300 * time.Millisecond)
				mm := a.engine().(*mac)
				_, _ = mm.menu.request(map[string]any{"view": "minihost", "id": v.id, "host": w.ID()})
				time.Sleep(800 * time.Millisecond)
				_ = v.Hide()
				time.Sleep(300 * time.Millisecond)
				n1 := len(frames)
				time.Sleep(2 * time.Second)
				results["minimized frames"] = itoa(int64(len(frames) - n1))
				if r, err := v.Call("Runtime.evaluate", map[string]any{"expression": "document.visibilityState", "returnByValue": true}); err == nil {
					results["minimized page"] = string(r)
				}
				_, _ = mm.menu.request(map[string]any{"view": "minihost", "id": v.id, "host": w.ID(), "restore": true})
				time.Sleep(800 * time.Millisecond)
				_, _ = v.Call("Page.stopScreencast", nil)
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
	// The frames are what a phone needs; the page may still say "hidden" (macOS counts a transparent window occluded)
	if n, _ := strconv.Atoi(results["minimized frames"]); n < 30 {
		t.Errorf("with the app's window minimized: %s frames in 2 s (page %s)", results["minimized frames"], results["minimized page"])
	}
	for _, want := range []string{`"viewKey":true`, `"hostKeyLook":1`, `"hostActiveLook":1`} {
		if !strings.Contains(results["key state"], want) {
			t.Errorf("key state %s, want %s", results["key state"], want)
		}
	}
	if !strings.Contains(results["same bounds title back"], `"host"`) {
		t.Errorf("the app window's title after telling it apart: %s, want host", results["same bounds title back"])
	}
	if results["same bounds place"] != "" || results["same bounds host"] != "first" || results["same bounds height back"] != "yes" {
		t.Errorf("two app windows at the same bounds: the view went on the %s one (height back: %s, %s)", results["same bounds host"], results["same bounds height back"], results["same bounds place"])
	}
	if !strings.Contains(results["key state"], `"mask":0`) {
		t.Errorf("key state %s: the view's window can be resized by hand (style mask not 0)", results["key state"])
	}
	if !strings.Contains(results["key after steal"], `"hostKey":true`) {
		t.Errorf("the view made key without a press: %s, want the app's window key", results["key after steal"])
	}
	if !strings.Contains(results["key after app click"], `"hostKey":true`) {
		t.Errorf("after a press on the app's window: %s, want the app's window key", results["key after app click"])
	}
	if !strings.Contains(results["hidden click"], `"1"`) {
		t.Errorf("a click on a hidden view: %s", results["hidden click"])
	}
	if n, _ := strconv.Atoi(results["hidden frames"]); n < 30 {
		t.Errorf("a hidden view: %s frames in 2 s, want it still painting", results["hidden frames"])
	}
	if results["events"] == "0" {
		t.Error("no events from the view's page")
	}
}

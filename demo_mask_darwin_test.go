package lightron

import (
	"io"
	"net/http"
	"os"
	"strings"
	"testing"
	"time"
)

// TestDemoMask shows a view with a hole over a "menu" of the app's page, for a person to look at and click, for a
// minute: LIGHTRON_VIEW_DEMO=1 go test -run DemoMask -v .
func TestDemoMask(t *testing.T) {
	if os.Getenv("LIGHTRON_VIEW_DEMO") == "" {
		t.Skip("set LIGHTRON_VIEW_DEMO=1 (a window to look at for a minute)")
	}
	page := `<!doctype html><title>mask demo</title>
<body style="margin:0;font:16px system-ui;background:#1e1e1e;color:#ddd">
<div style="padding:12px">The box on the right is a real browser window (a view). The red box is this page, seen through a hole in it.</div>
<div style="position:fixed;left:300px;top:60px;width:560px;height:420px;background:#444"></div>
<div id=menu onclick="this.dataset.n = +(this.dataset.n||0) + 1; this.textContent = 'MENU of the app — clicks: ' + this.dataset.n"
 style="position:fixed;left:450px;top:200px;width:260px;height:120px;background:#d33;color:#fff;display:grid;place-items:center;cursor:pointer;border-radius:10px">MENU of the app — click me</div>`
	done := make(chan struct{})
	go func() {
		defer close(done)
		_ = Run(Options{
			Name: "Lightron Mask Demo", ID: "dev.lightron.maskdemo", DataDir: t.TempDir(),
			Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { _, _ = io.WriteString(w, page) }),
			Window:  WindowOptions{Width: 960, Height: 600},
			Logf:    t.Logf,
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
					return
				}
				time.Sleep(time.Second)
				v, err := a.OpenView(ViewOptions{Profile: "demo", URL: "https://example.com/"})
				if err != nil {
					t.Error(err)
					return
				}
				time.Sleep(1500 * time.Millisecond)
				// a page that never stops moving
				_, _ = v.Call("Runtime.evaluate", map[string]any{"expression": `(() => {
					const d = document.createElement("div"); d.style = "position:fixed;left:0;top:0;font:bold 40px system-ui;white-space:nowrap";
					d.textContent = "a live page, moving and changing colour"; document.body.append(d);
					let t = 0; setInterval(() => { t++; document.body.style.background = "hsl(" + (t * 3 % 360) + ",70%,75%)";
						d.style.transform = "translate(" + (t * 4 % 500) + "px," + (100 + 120 * Math.sin(t / 10)) + "px)" }, 30) })()`})
				dpr := 2.0
				if r, err := w.Call("Runtime.evaluate", map[string]any{"expression": "devicePixelRatio", "returnByValue": true}); err == nil && strings.Contains(string(r), `"value":1`) {
					dpr = 1
				}
				if err := v.Place(w, 300, 60, 560, 420, dpr); err != nil {
					t.Error("place:", err)
				}
				time.Sleep(300 * time.Millisecond)
				// the menu is at 450,200 on the page = 150,140 in the box
				if err := v.Mask([][5]float64{{150, 140, 260, 120, 10}}, dpr); err != nil {
					t.Error("mask:", err)
				}
				t.Log("look at the window for three minutes: the red menu should show through the live page, and take clicks")
				time.Sleep(180 * time.Second)
				if r, err := w.Call("Runtime.evaluate", map[string]any{"expression": "document.getElementById('menu').dataset.n || '0'", "returnByValue": true}); err == nil {
					t.Logf("clicks on the app's menu through the hole: %s", r)
				}
			},
		})
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Minute):
		t.Fatal("didn't end")
	}
}

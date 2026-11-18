package lightron

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// Views on macOS (views.go): the page is an --app window of the engine in the view's profile, opened by the engine's
// command line (the DevTools protocol can't make a page in another profile: Target.createTarget only knows the
// default context). The profile is a directory of the engine's user data directory (ViewOptions.Profile says why).
// The window is found by the bounds the protocol reports for it and made a borderless child of an app window by the
// menu library (internal/macmenu/objc/menu.m, "views").

// viewMarker: the blank page a view's window opens on, so attach can tell it from the app's windows and popups.
const viewMarker = "lightron-view-"

var viewMarkerRE = regexp.MustCompile(viewMarker + `([0-9a-f]{16})`)

var profileNameRE = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

func (a *App) openView(o ViewOptions) (*View, error) {
	m, ok := a.engine().(*mac)
	if !ok || m == nil {
		return nil, ErrUnsupported
	}
	if m.menu == nil {
		return nil, errors.New("lightron: views need the menu library (the engine copy)")
	}
	name := o.Profile
	if !profileNameRE.MatchString(name) || strings.EqualFold(name, "Default") || strings.EqualFold(name, "System Profile") || strings.EqualFold(name, "Guest Profile") {
		return nil, fmt.Errorf("lightron: ViewOptions.Profile %q: letters, digits, - and _, not the app's own", name)
	}
	dir := filepath.Join(m.profile, name)
	if fi, err := os.Lstat(dir); err == nil && fi.Mode()&os.ModeSymlink != 0 {
		// an older Lightron linked profiles in: their cookies never reached the disk; start a real one
		_ = os.Remove(dir)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, err
	}
	noTranslate(dir)
	b := make([]byte, 8)
	_, _ = rand.Read(b)
	v := &View{app: a, id: hex.EncodeToString(b), opts: o}
	attached := make(chan struct{})
	m.viewsMu.Lock()
	if m.views == nil {
		m.views = map[string]*View{}
		m.viewWait = map[string]chan struct{}{}
	}
	m.views[v.id] = v
	m.viewWait[v.id] = attached
	m.viewsMu.Unlock()
	fail := func(err error) (*View, error) {
		m.viewsMu.Lock()
		delete(m.views, v.id)
		delete(m.viewWait, v.id)
		m.viewsMu.Unlock()
		return nil, err
	}
	marker := "data:text/html,<title>" + viewMarker + v.id + "</title>"
	cmd := exec.Command(m.exe, "--user-data-dir="+m.profile, "--profile-directory="+name, "--app="+marker, "--test-type")
	if err := cmd.Start(); err != nil {
		return fail(err)
	}
	go func() { _ = cmd.Wait() }()
	select {
	case <-attached:
	case <-time.After(15 * time.Second):
		return fail(errors.New("lightron: the view's window didn't open"))
	}
	// Find its window by its bounds, and take it off screen until Place
	var adoptErr error
	for i := 0; i < 20; i++ {
		raw, err := m.c.Call("", "Browser.getWindowForTarget", map[string]any{"targetId": v.target})
		if err == nil {
			var r struct {
				WindowID int `json:"windowId"`
				Bounds   struct {
					Left, Top, Width, Height float64
				} `json:"bounds"`
			}
			_ = json.Unmarshal(raw, &r)
			v.window = r.WindowID
			res, err := m.menu.request(map[string]any{"view": "adopt", "id": v.id, "frame": []float64{r.Bounds.Left, r.Bounds.Top, r.Bounds.Width, r.Bounds.Height}})
			if err == nil && res.OK {
				adoptErr = nil
				break
			}
			adoptErr = fmt.Errorf("lightron: find the view's window: %v %s", err, res.Error)
		} else {
			adoptErr = err
		}
		time.Sleep(100 * time.Millisecond)
	}
	if adoptErr != nil {
		v.close()
		return fail(adoptErr)
	}
	if o.URL != "" {
		u, _ := json.Marshal(o.URL)
		if _, err := m.c.Call(v.session, "Runtime.evaluate", map[string]any{"expression": "location.replace(" + string(u) + ")"}); err != nil {
			v.close()
			return fail(err)
		}
	}
	return v, nil
}

// viewAttach: a view's page attached (attach saw the marker). Nothing is enabled on it: its domains are the
// caller's.
func (m *mac) viewAttach(session, target, u string, run func()) bool {
	id := viewMarkerRE.FindStringSubmatch(u)
	if id == nil {
		if dec, err := url.PathUnescape(u); err == nil {
			id = viewMarkerRE.FindStringSubmatch(dec)
		}
	}
	if id == nil {
		return false
	}
	m.viewsMu.Lock()
	v := m.views[id[1]]
	ch := m.viewWait[id[1]]
	delete(m.viewWait, id[1])
	m.viewsMu.Unlock()
	if v == nil {
		return false
	}
	v.mu.Lock()
	v.target, v.session = target, session
	v.mu.Unlock()
	run()
	if ch != nil {
		close(ch)
	}
	return true
}

// viewBySession / viewByTarget: the view a page session / target is, or nil.
func (m *mac) viewBySession(s string) *View {
	if s == "" {
		return nil
	}
	m.viewsMu.Lock()
	defer m.viewsMu.Unlock()
	for _, v := range m.views {
		if v.session == s {
			return v
		}
	}
	return nil
}

func (m *mac) viewByTarget(t string) *View {
	m.viewsMu.Lock()
	defer m.viewsMu.Unlock()
	for _, v := range m.views {
		if v.target == t {
			return v
		}
	}
	return nil
}

// viewPopup: a page in a view opened another. It would be an ordinary tabbed window of the profile: close it and
// give its URL to the view's OnPopup.
func (m *mac) viewPopup(v *View, target string) {
	for i := 0; i < 50; i++ {
		r, err := m.c.Call("", "Target.getTargetInfo", map[string]any{"targetId": target})
		if err != nil {
			return
		}
		var ti struct {
			TargetInfo struct{ URL string } `json:"targetInfo"`
		}
		_ = json.Unmarshal(r, &ti)
		if u := ti.TargetInfo.URL; u != "" && u != "about:blank" {
			_, _ = m.c.Call("", "Target.closeTarget", map[string]any{"targetId": target})
			if v.opts.OnPopup != nil {
				go v.opts.OnPopup(u)
			}
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	_, _ = m.c.Call("", "Target.closeTarget", map[string]any{"targetId": target})
}

// viewGone: its page detached (closed, crashed away, the browser quitting).
func (m *mac) viewGone(session string) {
	v := m.viewBySession(session)
	if v == nil {
		return
	}
	v.mu.Lock()
	was := v.closed
	v.closed = true
	v.mu.Unlock()
	m.viewsMu.Lock()
	delete(m.views, v.id)
	m.viewsMu.Unlock()
	if m.menu != nil {
		go func() { _, _ = m.menu.request(map[string]any{"view": "forget", "id": v.id}) }()
	}
	if !was && v.opts.OnClose != nil {
		go v.opts.OnClose()
	}
}

func (v *View) engine() (*mac, error) {
	m, ok := v.app.engine().(*mac)
	if !ok || m == nil {
		return nil, ErrUnsupported
	}
	v.mu.Lock()
	closed := v.closed
	v.mu.Unlock()
	if closed {
		return nil, errors.New("lightron: the view is closed")
	}
	return m, nil
}

func (v *View) call(method string, params any) (json.RawMessage, error) {
	m, err := v.engine()
	if err != nil {
		return nil, err
	}
	v.mu.Lock()
	s := v.session
	v.mu.Unlock()
	return m.c.Call(s, method, params)
}

// distinct runs ask with the app window w's title set to a token of its own for a moment (the library then picks the
// window by it), then puts the page's title back. Its height made a pixel shorter instead: Chrome resized the view's
// window along with it (measured: the view 592 high after its host went 600 → 592 → 600).
func (m *mac) distinct(w *Window, ask func(title string) (viewReply, error)) (viewReply, error) {
	raw, err := w.Call("Runtime.evaluate", map[string]any{"expression": "document.title", "returnByValue": true})
	if err != nil {
		return viewReply{}, err
	}
	var old struct {
		Result struct {
			Value string `json:"value"`
		} `json:"result"`
	}
	_ = json.Unmarshal(raw, &old)
	token := fmt.Sprintf("lightron-host-%d", time.Now().UnixNano())
	set := func(t string) {
		js, _ := json.Marshal(t)
		_, _ = w.Call("Runtime.evaluate", map[string]any{"expression": "document.title = " + string(js)})
	}
	set(token)
	defer set(old.Result.Value)
	var res viewReply
	for i := 0; i < 20; i++ { // the window takes the page's new title on a later turn of the browser's loop
		time.Sleep(25 * time.Millisecond)
		if res, err = ask(token); err != nil || res.OK || res.Error != "no app window with that title" {
			break
		}
	}
	return res, err
}

func (v *View) place(w *Window, x, y, width, height, dpr float64) error {
	m, err := v.engine()
	if err != nil {
		return err
	}
	if w == nil {
		return errors.New("lightron: Place needs the app window")
	}
	raw, err := m.c.Call("", "Browser.getWindowForTarget", map[string]any{"targetId": w.id})
	if err != nil {
		return err
	}
	var hb struct {
		Bounds struct {
			Left, Top, Width, Height float64
			WindowState              string `json:"windowState"`
		} `json:"bounds"`
	}
	_ = json.Unmarshal(raw, &hb)
	ask := func(title string) (viewReply, error) {
		return m.menu.request(map[string]any{"view": "place", "id": v.id, "host": w.id, "hostTitle": title,
			"hostFrame": []float64{hb.Bounds.Left, hb.Bounds.Top, hb.Bounds.Width, hb.Bounds.Height},
			"rect":      []float64{x, y, width, height}, "dpr": dpr})
	}
	res, err := ask("")
	if err == nil && !res.OK && res.Error == "ambiguous" {
		// another app window has the same bounds: told apart by a title of its own for a moment
		res, err = m.distinct(w, ask)
	}
	if err != nil {
		return err
	}
	if !res.OK {
		return errors.New("lightron: place the view: " + res.Error)
	}
	if len(res.Bounds) != 4 {
		return nil
	}
	want := map[string]any{"left": int(res.Bounds[0]), "top": int(res.Bounds[1]), "width": int(res.Bounds[2]), "height": int(res.Bounds[3])}
	// Set, then read back: the browser sometimes puts an --app window back where it remembers it (its saved
	// placement) just after (measured: 900x568 instead of 420x300 one run in two)
	for i := 0; i < 5; i++ {
		if _, err = m.c.Call("", "Browser.setWindowBounds", map[string]any{"windowId": v.window, "bounds": want}); err != nil {
			return err
		}
		time.Sleep(time.Duration(30*(i+1)) * time.Millisecond)
		raw, err := m.c.Call("", "Browser.getWindowBounds", map[string]any{"windowId": v.window})
		if err != nil {
			return err
		}
		var got struct {
			Bounds struct{ Left, Top, Width, Height int } `json:"bounds"`
		}
		_ = json.Unmarshal(raw, &got)
		b := got.Bounds
		if b.Left == want["left"] && b.Top == want["top"] && b.Width == want["width"] && b.Height == want["height"] {
			return nil
		}
	}
	return nil
}

func (v *View) hide() error {
	m, err := v.engine()
	if err != nil {
		return err
	}
	res, err := m.menu.request(map[string]any{"view": "hide", "id": v.id})
	if err != nil {
		return err
	}
	if !res.OK {
		return errors.New("lightron: hide the view: " + res.Error)
	}
	return nil
}

func (v *View) close() {
	m, ok := v.app.engine().(*mac)
	if !ok || m == nil {
		return
	}
	v.mu.Lock()
	t := v.target
	v.mu.Unlock()
	if t != "" {
		_, _ = m.c.Call("", "Target.closeTarget", map[string]any{"targetId": t})
	}
}

// viewReply is the menu library's answer to a view command.
type viewReply struct {
	OK     bool      `json:"ok"`
	Error  string    `json:"error"`
	Bounds []float64 `json:"bounds"`
	Raw    string    `json:"-"` // the whole answer, for tests' probes
}

func isViewMarker(u string) bool { return strings.Contains(u, viewMarker) }

// viewPending: a view is opening (its page not attached yet).
func (m *mac) viewPending() bool {
	m.viewsMu.Lock()
	defer m.viewsMu.Unlock()
	return len(m.viewWait) > 0
}

// targetURL: a page's URL once it has one (an --app window may attach before its URL is set), briefly.
func (m *mac) targetURL(target, u string) string {
	for i := 0; i < 10 && (u == "" || u == "about:blank"); i++ {
		time.Sleep(50 * time.Millisecond)
		r, err := m.c.Call("", "Target.getTargetInfo", map[string]any{"targetId": target})
		if err != nil {
			break
		}
		var ti struct {
			TargetInfo struct{ URL string } `json:"targetInfo"`
		}
		_ = json.Unmarshal(r, &ti)
		u = ti.TargetInfo.URL
	}
	return u
}

// noTranslate: the browser's "Translate this page?" bubble is a window of its own, over the app's: off, as in the
// app's profile (setPrefs). Passwords and autofill stay: a view is a browser the person uses. Written only while the
// profile isn't open (it's being opened now, in this browser, or nowhere else: ViewOptions.Profile).
func noTranslate(dir string) {
	p := filepath.Join(dir, "Preferences")
	prefs := map[string]any{}
	if b, err := os.ReadFile(p); err == nil {
		if json.Unmarshal(b, &prefs) != nil {
			return
		}
	}
	if !setPref(prefs, []string{"translate", "enabled"}, false) {
		return
	}
	if b, err := json.Marshal(prefs); err == nil {
		_ = os.WriteFile(p, b, 0o600)
	}
}

func (a *App) enginePath() string {
	if m, ok := a.engine().(*mac); ok && m != nil {
		return m.exe
	}
	return ""
}

func (a *App) browserDataDir() string {
	if m, ok := a.engine().(*mac); ok && m != nil {
		return m.profile
	}
	return ""
}

func (v *View) mask(holes [][5]float64, dpr float64) error {
	m, err := v.engine()
	if err != nil {
		return err
	}
	if holes == nil {
		holes = [][5]float64{}
	}
	res, err := m.menu.request(map[string]any{"view": "mask", "id": v.id, "holes": holes, "dpr": dpr})
	if err != nil {
		return err
	}
	if !res.OK {
		return errors.New("lightron: mask the view: " + res.Error)
	}
	return nil
}

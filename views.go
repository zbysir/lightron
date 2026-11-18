package lightron

import (
	"encoding/json"
	"sync"
)

// A View is a browser window of the engine shown inside one of the app's windows: a page of any site, in a profile
// of its own, placed over a rect of the app's page (an embedded browser pane). On macOS it is a borderless child
// window of the app's window, so it moves, minimizes and stacks with it; the app's page keeps an empty box where it
// goes and says where that box is (Place). Its page is driven over the DevTools protocol (Call, OnEvent) like any
// other: Lightron leaves its domains alone, adds no bridge and no scripts. macOS only (ErrUnsupported elsewhere).
//
// Like Electron's WebContentsView, it is above the app's page: the app's own menus or dialogs over the box are
// covered by it, so the app hides the view (Hide) while one is open there.
type View struct {
	app  *App
	id   string
	opts ViewOptions

	mu      sync.Mutex
	target  string // the DevTools target of its page
	session string
	window  int // the browser's window id (Browser.getWindowForTarget)
	closed  bool
}

// ViewOptions for App.OpenView.
type ViewOptions struct {
	// Profile: the name of the browser profile the view's page runs in (letters, digits, '-', '_'; not "Default",
	// the app's own). It lives in the engine's user data directory (BrowserDataDir), made on first use: the browser's
	// network service, which keeps the cookies, is sandboxed to that directory, and a profile linked in from elsewhere
	// kept its cookies in memory only (signed out at every restart, measured). A browser of your own may run it while
	// the app is closed: --user-data-dir=<BrowserDataDir> --profile-directory=<Profile>, the same program (EnginePath),
	// --use-mock-keychain (cookies use the engine's own key). Never while the app runs: the browser's lock on the
	// directory then makes your launch hand over to the app's browser and exit.
	Profile string
	// URL to load; "" leaves a blank page (the caller navigates it, e.g. once its own DevTools domains are on).
	URL string
	// OnEvent gets every DevTools event of the view's page, in order, on Lightron's reading goroutine: don't block,
	// and call back into the browser from a goroutine of your own.
	OnEvent func(method string, params json.RawMessage)
	// OnPopup: a page in the view opened another (a target=_blank link, window.open). The browser would put it in an
	// ordinary tabbed window; Lightron closes it and hands you its URL: OpenView it to show it as a view too.
	OnPopup func(url string)
	// OnClose: the view's page is gone (Close, the page closed itself, the browser quit).
	OnClose func()
}

// OpenView opens a view, out of sight (as Hide) until Place. It blocks until its page exists (a few hundred ms).
func (a *App) OpenView(o ViewOptions) (*View, error) { return a.openView(o) }

// ID is the view's identifier.
func (v *View) ID() string { return v.id }

// TargetID is the DevTools target of the view's page.
func (v *View) TargetID() string {
	v.mu.Lock()
	defer v.mu.Unlock()
	return v.target
}

// Call sends a DevTools command to the view's page.
func (v *View) Call(method string, params any) (json.RawMessage, error) {
	return v.call(method, params)
}

// Place shows the view over a rect of w's page: x, y, width, height in the page's CSS pixels from its viewport's
// top-left (getBoundingClientRect), dpr the page's devicePixelRatio (so the page's zoom counts). Call it again when
// the box moves or resizes; the window itself moving needs nothing.
func (v *View) Place(w *Window, x, y, width, height, dpr float64) error {
	return v.place(w, x, y, width, height, dpr)
}

// Hide takes the view out of sight until the next Place: transparent and letting clicks through, but still on screen
// for the browser, so its page keeps painting and running (a screencast elsewhere, an agent driving it). Taken off
// screen for real, the browser stopped painting it. Run the browser with --disable-backgrounding-occluded-windows,
// --disable-renderer-backgrounding and --disable-background-timer-throttling (Options.BrowserArgs) for this: macOS
// counts a transparent window occluded, and without them its page went "hidden" and slowed to a few frames. A view on a window being minimized comes
// off it first, the same way (AppKit would take it off screen with its parent).
func (v *View) Hide() error { return v.hide() }

// Mask cuts holes in the view where the app's page has something over its box (a menu, a dialog): x, y, width,
// height in CSS pixels from the box's top-left, and the corner radius (0 = square: a rounded menu needs its own, or its
// corners show the app's page behind it instead of the live page), dpr as for Place. The app's page shows through them, and clicks there go to it
// (the view's window lets the mouse through while the pointer is in a hole);
// the page all around stays live. nil holes: none. Experimental (macOS): it needs the browser to keep the window
// non-opaque.
func (v *View) Mask(holes [][5]float64, dpr float64) error { return v.mask(holes, dpr) }

// Close closes the view's page.
func (v *View) Close() { v.close() }

// BrowserDataDir is the engine's user data directory (macOS; "" elsewhere): the app's profile ("Default") and the
// views' (ViewOptions.Profile). Lightron waits for any other browser on it to quit before starting its own.
func (a *App) BrowserDataDir() string { return a.browserDataDir() }

// EnginePath is the browser executable the app's windows run in (macOS: the re-signed copy of the user's browser),
// "" where there is none (Windows: WebView2). For an app that runs a browser of its own on the same profiles (a
// headless one for while the app is closed): the same program keeps what the browser ties to it (device-bound
// sign-ins, keychain grants) working in both.
func (a *App) EnginePath() string { return a.enginePath() }

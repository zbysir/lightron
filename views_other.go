//go:build !darwin

package lightron

import "encoding/json"

func (a *App) openView(ViewOptions) (*View, error)        { return nil, ErrUnsupported }
func (v *View) call(string, any) (json.RawMessage, error) { return nil, ErrUnsupported }
func (v *View) place(*Window, float64, float64, float64, float64, float64) error {
	return ErrUnsupported
}
func (v *View) hide() error { return ErrUnsupported }
func (v *View) close()      {}

func (a *App) enginePath() string { return "" }

func (a *App) browserDataDir() string { return "" }

func (v *View) mask([][5]float64, float64) error { return ErrUnsupported }

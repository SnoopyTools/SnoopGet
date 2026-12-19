// SnoopGet core: a tiny C bridge over ipatool's App Store client.
//
// CI copies this folder into a checkout of github.com/majd/ipatool (as
// ./snoopbridge) and builds it with -buildmode=c-archive for iOS, so it can use
// ipatool's packages and its exact go.sum. Every exported call takes/returns
// UTF-8 C strings; results are JSON. Free returned strings with SnoopFree.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"time"
	"unsafe"

	cookiejar "github.com/juju/persistent-cookiejar"
	"github.com/majd/ipatool/v2/pkg/appstore"
	"github.com/majd/ipatool/v2/pkg/util/machine"
	"github.com/majd/ipatool/v2/pkg/util/operatingsystem"
	"github.com/schollz/progressbar/v3"
)

func main() {}

// ---------------------------------------------------------------- state

var (
	initMu   sync.Mutex
	opMu     sync.Mutex // ipatool/Unicorn work runs one operation at a time
	store    appstore.AppStore
	stateDir string

	dlMu     sync.Mutex
	dlState  = downloadState{State: "idle"}
	dlBar    *progressbar.ProgressBar
	dlCancel context.CancelFunc
)

type downloadState struct {
	State    string  `json:"state"` // idle, preparing, downloading, finishing, done, error, cancelled
	BundleID string  `json:"bundleId,omitempty"`
	Name     string  `json:"name,omitempty"`
	Version  string  `json:"version,omitempty"`
	Bytes    int64   `json:"bytes"`
	Total    int64   `json:"total"`
	Fraction float64 `json:"fraction"`
	Path     string  `json:"path,omitempty"`
	Error    string  `json:"error,omitempty"`
}

// ---------------------------------------------------------------- C helpers

func cstr(s string) *C.char { return C.CString(s) }

func gostr(p *C.char) string {
	if p == nil {
		return ""
	}
	return C.GoString(p)
}

func reply(v interface{}) *C.char {
	b, err := json.Marshal(v)
	if err != nil {
		return cstr(`{"ok":false,"error":"json encode failed"}`)
	}
	return cstr(string(b))
}

func fail(err error) *C.char {
	return reply(map[string]interface{}{"ok": false, "error": err.Error()})
}

// guard turns a Go panic into a JSON error instead of killing the app.
func guard(out **C.char) {
	if r := recover(); r != nil {
		*out = reply(map[string]interface{}{
			"ok":    false,
			"error": fmt.Sprintf("internal error: %v", r),
			"stack": string(debug.Stack()),
		})
	}
}

//export SnoopFree
func SnoopFree(p *C.char) { C.free(unsafe.Pointer(p)) }

// ---------------------------------------------------------------- storage

// fileKeychain keeps ipatool's account record in the app's sandbox. The iOS
// keychain is avoided on purpose: LiveContainer guests often can't use it.
type fileKeychain struct{ dir string }

func (k fileKeychain) path(key string) string {
	return filepath.Join(k.dir, "kc-"+strings.ReplaceAll(key, "/", "_"))
}

func (k fileKeychain) Get(key string) ([]byte, error) {
	b, err := os.ReadFile(k.path(key))
	if err != nil {
		return nil, fmt.Errorf("keychain item %q not found: %w", key, err)
	}
	return b, nil
}

func (k fileKeychain) Set(key string, data []byte) error {
	return os.WriteFile(k.path(key), data, 0o600)
}

func (k fileKeychain) Remove(key string) error {
	err := os.Remove(k.path(key))
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	return err
}

// fixedMachine gives Apple a stable device identity. Sandboxed apps can't read
// the real Wi-Fi MAC (iOS returns 02:00:00:00:00:00 to everyone), so a random
// one is generated once and kept.
type fixedMachine struct {
	machine.Machine
	mac string
}

func (m fixedMachine) MacAddress() (string, error) { return m.mac, nil }
func (m fixedMachine) HomeDirectory() string       { return os.Getenv("HOME") }

func loadOrCreateMac(dir string) string {
	p := filepath.Join(dir, "device-mac")
	if b, err := os.ReadFile(p); err == nil && len(strings.TrimSpace(string(b))) == 17 {
		return strings.TrimSpace(string(b))
	}
	b := make([]byte, 6)
	_, _ = rand.Read(b)
	b[0] = (b[0] &^ 0x03) // globally administered, unicast: looks like real hardware
	mac := fmt.Sprintf("%02x:%02x:%02x:%02x:%02x:%02x", b[0], b[1], b[2], b[3], b[4], b[5])
	_ = os.WriteFile(p, []byte(mac), 0o600)
	return mac
}

// ---------------------------------------------------------------- init

// SnoopInit prepares the client. dir is a writable folder (Application Support),
// home is the app's sandbox home and tmp its temp folder. Apps launched under a
// debugger (StikJIT etc.) can start with an empty environment, and ipatool needs
// $HOME for its cache and $TMPDIR for temp files.
//
//export SnoopInit
func SnoopInit(dir, home, tmp *C.char) (out *C.char) {
	defer guard(&out)
	initMu.Lock()
	defer initMu.Unlock()

	if h := gostr(home); h != "" {
		_ = os.Setenv("HOME", h)
		_ = os.Setenv("XDG_CACHE_HOME", filepath.Join(h, "Library", "Caches"))
	}
	if t := gostr(tmp); t != "" {
		_ = os.Setenv("TMPDIR", t)
	}

	d := gostr(dir)
	if d == "" {
		return fail(errors.New("no state directory"))
	}
	if err := os.MkdirAll(d, 0o700); err != nil {
		return fail(err)
	}
	stateDir = d

	jar, err := cookiejar.New(&cookiejar.Options{Filename: filepath.Join(d, "cookies")})
	if err != nil {
		return fail(fmt.Errorf("cookie jar: %w", err))
	}

	osys := operatingsystem.New()
	m := fixedMachine{Machine: machine.New(machine.Args{OS: osys}), mac: loadOrCreateMac(d)}

	store = appstore.NewAppStore(appstore.Args{
		Keychain:        fileKeychain{dir: d},
		CookieJar:       jar,
		OperatingSystem: osys,
		Machine:         m,
	})
	return reply(map[string]interface{}{"ok": true})
}

func ready() error {
	if store == nil {
		return errors.New("core not initialised")
	}
	return nil
}

// ---------------------------------------------------------------- account

type accountOut struct {
	Email      string `json:"email"`
	Name       string `json:"name"`
	StoreFront string `json:"storeFront"`
}

func toAccountOut(a appstore.Account) accountOut {
	return accountOut{Email: a.Email, Name: a.Name, StoreFront: a.StoreFront}
}

//export SnoopAccount
func SnoopAccount() (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	info, err := store.AccountInfo()
	if err != nil {
		return reply(map[string]interface{}{"ok": true, "signedIn": false})
	}
	return reply(map[string]interface{}{"ok": true, "signedIn": true, "account": toAccountOut(info.Account)})
}

// SnoopLogin signs in. Call first with an empty code; if the reply has
// "needsCode": true, ask for the 2FA code and call again with it.
//
//export SnoopLogin
func SnoopLogin(email, password, code *C.char) (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	opMu.Lock()
	defer opMu.Unlock()

	res, err := store.Login(appstore.LoginInput{
		Email:    strings.TrimSpace(gostr(email)),
		Password: gostr(password),
		AuthCode: strings.TrimSpace(gostr(code)),
	})
	if errors.Is(err, appstore.ErrAuthCodeRequired) {
		return reply(map[string]interface{}{"ok": false, "needsCode": true, "error": "Enter the 2FA code sent to your devices."})
	}
	if err != nil {
		return fail(err)
	}
	return reply(map[string]interface{}{"ok": true, "account": toAccountOut(res.Account)})
}

//export SnoopLogout
func SnoopLogout() (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	opMu.Lock()
	defer opMu.Unlock()
	if err := store.Revoke(); err != nil {
		// Still forget local credentials even if Apple-side revoke fails.
		_ = fileKeychain{dir: stateDir}.Remove("account")
	}
	return reply(map[string]interface{}{"ok": true})
}

// currentAccount returns the saved account, refreshing an expired token once.
func currentAccount() (appstore.Account, error) {
	info, err := store.AccountInfo()
	if err != nil {
		return appstore.Account{}, errors.New("not signed in")
	}
	return info.Account, nil
}

func relogin(acc appstore.Account) (appstore.Account, error) {
	res, err := store.Login(appstore.LoginInput{Email: acc.Email, Password: acc.Password})
	if err != nil {
		return acc, fmt.Errorf("session expired and re-login failed (sign out and in again): %w", err)
	}
	return res.Account, nil
}

// ---------------------------------------------------------------- search

type appOut struct {
	ID       int64   `json:"id"`
	BundleID string  `json:"bundleId"`
	Name     string  `json:"name"`
	Version  string  `json:"version"`
	Price    float64 `json:"price"`
}

func toAppOut(a appstore.App) appOut {
	return appOut{ID: a.ID, BundleID: a.BundleID, Name: a.Name, Version: a.Version, Price: a.Price}
}

//export SnoopSearch
func SnoopSearch(term *C.char, limit C.int) (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	opMu.Lock()
	defer opMu.Unlock()

	acc, err := currentAccount()
	if err != nil {
		return fail(err)
	}
	n := int64(limit)
	if n <= 0 || n > 50 {
		n = 20
	}
	res, err := store.Search(appstore.SearchInput{Account: acc, Term: gostr(term), Limit: n})
	if err != nil {
		return fail(err)
	}
	apps := make([]appOut, 0, len(res.Results))
	for _, a := range res.Results {
		apps = append(apps, toAppOut(a))
	}
	return reply(map[string]interface{}{"ok": true, "apps": apps})
}

func lookup(acc appstore.Account, bundleID string) (appstore.App, error) {
	res, err := store.Lookup(appstore.LookupInput{Account: acc, BundleID: bundleID})
	if err != nil {
		return appstore.App{}, err
	}
	return res.App, nil
}

// SnoopVersions lists external version IDs (newest last, as Apple returns them).
//
//export SnoopVersions
func SnoopVersions(bundleID *C.char) (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	opMu.Lock()
	defer opMu.Unlock()

	acc, err := currentAccount()
	if err != nil {
		return fail(err)
	}
	app, err := lookup(acc, gostr(bundleID))
	if err != nil {
		return fail(err)
	}
	res, err := store.ListVersions(appstore.ListVersionsInput{Context: context.Background(), Account: acc, App: app})
	if errors.Is(err, appstore.ErrPasswordTokenExpired) {
		if acc, err = relogin(acc); err == nil {
			res, err = store.ListVersions(appstore.ListVersionsInput{Context: context.Background(), Account: acc, App: app})
		}
	}
	if err != nil {
		return fail(err)
	}
	return reply(map[string]interface{}{"ok": true, "versions": res.ExternalVersionIdentifiers, "latest": res.LatestExternalVersionID})
}

// lookupCache keeps the last looked-up app so walking a version list doesn't
// repeat the lookup for every row. Guarded by opMu.
var lookupCache struct {
	bundleID string
	app      appstore.App
}

// SnoopVersionInfo returns the real version number (CFBundleShortVersionString)
// and release date for one external version ID. ipatool reads them from the
// IPA's Info.plist with a few small range requests, so no full download.
// Needs the app in your purchase history ("needsLicense" if not).
//
//export SnoopVersionInfo
func SnoopVersionInfo(bundleID, versionID *C.char) (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	opMu.Lock()
	defer opMu.Unlock()

	bid := strings.TrimSpace(gostr(bundleID))
	ver := strings.TrimSpace(gostr(versionID))
	if bid == "" || ver == "" {
		return fail(errors.New("bundle ID and version ID are required"))
	}
	acc, err := currentAccount()
	if err != nil {
		return fail(err)
	}

	app := lookupCache.app
	if lookupCache.bundleID != bid {
		app, err = lookup(acc, bid)
		if errors.Is(err, appstore.ErrPasswordTokenExpired) {
			if acc, err = relogin(acc); err == nil {
				app, err = lookup(acc, bid)
			}
		}
		if err != nil {
			return fail(err)
		}
		lookupCache.bundleID, lookupCache.app = bid, app
	}

	in := func() appstore.GetVersionMetadataInput {
		return appstore.GetVersionMetadataInput{Context: context.Background(), Account: acc, App: app, VersionID: ver}
	}
	res, err := store.GetVersionMetadata(in())
	if errors.Is(err, appstore.ErrPasswordTokenExpired) {
		if acc, err = relogin(acc); err == nil {
			res, err = store.GetVersionMetadata(in())
		}
	}
	if errors.Is(err, appstore.ErrLicenseRequired) {
		return reply(map[string]interface{}{"ok": false, "needsLicense": true,
			"error": "Download the app once first, then version numbers can be looked up."})
	}
	if err != nil {
		return fail(err)
	}
	date := ""
	if !res.ReleaseDate.IsZero() {
		date = res.ReleaseDate.UTC().Format(time.RFC3339)
	}
	return reply(map[string]interface{}{"ok": true, "version": res.DisplayVersion, "date": date})
}

// ---------------------------------------------------------------- download

func setDL(f func(s *downloadState)) {
	dlMu.Lock()
	f(&dlState)
	dlMu.Unlock()
}

// SnoopDownload starts a background download and returns at once. Poll
// SnoopStatus for progress. versionID may be empty for the latest version.
// If the app isn't in your purchase history and is free, it's "bought" first.
//
//export SnoopDownload
func SnoopDownload(bundleID, versionID, outDir *C.char) (out *C.char) {
	defer guard(&out)
	if err := ready(); err != nil {
		return fail(err)
	}
	dlMu.Lock()
	busy := dlState.State == "preparing" || dlState.State == "downloading" || dlState.State == "finishing"
	dlMu.Unlock()
	if busy {
		return fail(errors.New("a download is already running"))
	}

	bid := strings.TrimSpace(gostr(bundleID))
	ver := strings.TrimSpace(gostr(versionID))
	dir := gostr(outDir)
	if bid == "" || dir == "" {
		return fail(errors.New("bundle ID and output folder are required"))
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return fail(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	// Not OptionSetVisibility(false): an invisible bar ignores Add/Set, so the byte
	// count would stay at 0. Rendering goes to a no-op writer instead.
	bar := progressbar.NewOptions64(1, progressbar.OptionSetWriter(nopWriter{}), progressbar.OptionThrottle(250*time.Millisecond))

	dlMu.Lock()
	dlState = downloadState{State: "preparing", BundleID: bid}
	dlBar = bar
	dlCancel = cancel
	dlMu.Unlock()

	go runDownload(ctx, bid, ver, dir, bar)
	return reply(map[string]interface{}{"ok": true})
}

type nopWriter struct{}

func (nopWriter) Write(p []byte) (int, error) { return len(p), nil }

func runDownload(ctx context.Context, bid, ver, dir string, bar *progressbar.ProgressBar) {
	defer func() {
		if r := recover(); r != nil {
			setDL(func(s *downloadState) { s.State = "error"; s.Error = fmt.Sprintf("internal error: %v", r) })
		}
	}()
	opMu.Lock()
	defer opMu.Unlock()

	finishErr := func(err error) {
		setDL(func(s *downloadState) {
			if errors.Is(err, context.Canceled) || ctx.Err() != nil {
				s.State = "cancelled"
				s.Error = ""
				return
			}
			s.State = "error"
			s.Error = err.Error()
		})
	}

	acc, err := currentAccount()
	if err != nil {
		finishErr(err)
		return
	}

	app, err := lookup(acc, bid)
	if errors.Is(err, appstore.ErrPasswordTokenExpired) {
		if acc, err = relogin(acc); err == nil {
			app, err = lookup(acc, bid)
		}
	}
	if err != nil {
		finishErr(fmt.Errorf("lookup failed: %w", err))
		return
	}
	setDL(func(s *downloadState) { s.Name = app.Name; s.Version = app.Version })

	outPath := filepath.Join(dir, safeName(bid, app.Version, ver))
	in := func() appstore.DownloadInput {
		return appstore.DownloadInput{
			Context:           ctx,
			Account:           acc,
			App:               app,
			OutputPath:        outPath,
			Progress:          bar,
			ExternalVersionID: ver,
		}
	}

	setDL(func(s *downloadState) { s.State = "downloading" })
	var res appstore.DownloadOutput
	purchased := false
attempts:
	for attempt := 0; attempt < 4; attempt++ {
		res, err = store.Download(in())
		switch {
		case err == nil:
			break attempts
		case errors.Is(err, appstore.ErrPasswordTokenExpired):
			if acc, err = relogin(acc); err != nil {
				finishErr(err)
				return
			}
			continue
		case errors.Is(err, appstore.ErrLicenseRequired) && !purchased && app.Price == 0:
			perr := store.Purchase(appstore.PurchaseInput{Account: acc, App: app})
			if perr != nil && !errors.Is(perr, appstore.ErrLicenseAlreadyExists) {
				finishErr(fmt.Errorf("couldn't get a licence for this free app: %w", perr))
				return
			}
			purchased = true
			continue
		case errors.Is(err, appstore.ErrLicenseRequired):
			finishErr(errors.New("this paid app isn't in your purchase history"))
			return
		default:
			break attempts
		}
	}
	if err != nil {
		finishErr(err)
		return
	}

	setDL(func(s *downloadState) { s.State = "finishing" })
	if err := store.ReplicateSinf(appstore.ReplicateSinfInput{Sinfs: res.Sinfs, PackagePath: res.DestinationPath}); err != nil {
		finishErr(fmt.Errorf("downloaded, but adding the licence (sinf) failed: %w", err))
		return
	}

	setDL(func(s *downloadState) {
		s.State = "done"
		s.Path = res.DestinationPath
		s.Fraction = 1
	})
}

func safeName(bid, appVersion, versionID string) string {
	v := appVersion
	if versionID != "" {
		v = "v" + versionID
	}
	if v == "" {
		v = time.Now().Format("20060102-150405")
	}
	clean := func(s string) string {
		return strings.Map(func(r rune) rune {
			if r == '/' || r == ':' || r == '\\' || r == ' ' {
				return '_'
			}
			return r
		}, s)
	}
	return clean(bid) + "_" + clean(v) + ".ipa"
}

//export SnoopStatus
func SnoopStatus() (out *C.char) {
	defer guard(&out)
	dlMu.Lock()
	defer dlMu.Unlock()
	s := dlState
	if dlBar != nil && s.State == "downloading" {
		st := dlBar.State()
		s.Bytes = st.CurrentNum
		s.Total = dlBar.GetMax64()
		if s.Total > 1 {
			s.Fraction = float64(s.Bytes) / float64(s.Total)
		}
	}
	return reply(s)
}

//export SnoopCancel
func SnoopCancel() (out *C.char) {
	defer guard(&out)
	dlMu.Lock()
	c := dlCancel
	dlMu.Unlock()
	if c != nil {
		c()
	}
	return reply(map[string]interface{}{"ok": true})
}

//export SnoopResetStatus
func SnoopResetStatus() (out *C.char) {
	defer guard(&out)
	dlMu.Lock()
	if dlState.State != "preparing" && dlState.State != "downloading" && dlState.State != "finishing" {
		dlState = downloadState{State: "idle"}
		dlBar = nil
	}
	dlMu.Unlock()
	return reply(map[string]interface{}{"ok": true})
}

package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/ProtonMail/gluon/async"
	"github.com/ProtonMail/go-proton-api"
	"github.com/ProtonMail/gopenpgp/v2/crypto"
)

const (
	defaultHostURL    = proton.DefaultHostURL
	defaultAppVersion = "Other"
	defaultTimeout    = 45 * time.Second
)

// Envelope is the uniform JSON payload returned across the C ABI boundary.
type Envelope struct {
	OK    bool       `json:"ok"`
	Data  any        `json:"data,omitempty"`
	Error *BridgeErr `json:"error,omitempty"`
}

type BridgeErr struct {
	Kind   string     `json:"kind"`
	Code   int        `json:"code,omitempty"`
	Status int        `json:"status,omitempty"`
	Detail string     `json:"detail"`
	HV     *HVDetails `json:"hv,omitempty"`
}

type HVDetails struct {
	Methods []string `json:"methods"`
	Token   string   `json:"token"`
}

type AuthTokens struct {
	UID          string `json:"uid"`
	AccessToken  string `json:"accessToken"`
	RefreshToken string `json:"refreshToken"`
}

type AddressInfo struct {
	ID          string `json:"id"`
	Email       string `json:"email"`
	DisplayName string `json:"displayName"`
	Order       int    `json:"order"`
	Send        bool   `json:"send"`
	Receive     bool   `json:"receive"`
	Enabled     bool   `json:"enabled"`
}

type SessionInfo struct {
	UID            string        `json:"uid"`
	AccessToken    string        `json:"accessToken"`
	RefreshToken   string        `json:"refreshToken"`
	SaltedKeyPass  string        `json:"saltedKeyPass"`
	PrimaryAddress string        `json:"primaryAddress"`
	DisplayName    string        `json:"displayName"`
	Addresses      []AddressInfo `json:"addresses"`
}

// Session owns one authenticated (or mid-challenge) Proton client, its unlocked
// OpenPGP keyrings, and the latest refreshed tokens.
type Session struct {
	mu sync.RWMutex

	manager    *proton.Manager
	client     *proton.Client
	httpClient *http.Client
	hostURL    string
	appVersion string

	uid          string
	accessToken  string
	refreshToken string
	deauthed     bool

	// Pending login state, cleared as soon as keys are unlocked.
	pendingPassword []byte
	passwordMode    proton.PasswordMode

	// Unlocked state.
	unlocked      bool
	saltedKeyPass []byte
	user          proton.User
	addresses     []proton.Address
	userKR        *crypto.KeyRing
	addrKRs       map[string]*crypto.KeyRing
	primaryAddr   proton.Address

	// Cancellable long-poll context for WaitForChange.
	pollMu     sync.Mutex
	pollCancel context.CancelFunc

	// Session-wide lifecycle context canceled on Close.
	rootCtx    context.Context
	rootCancel context.CancelFunc
}

func newSession(hostURL, appVersion string, insecureTLS bool) *Session {
	if strings.TrimSpace(hostURL) == "" {
		hostURL = defaultHostURL
	}
	if strings.TrimSpace(appVersion) == "" {
		appVersion = defaultAppVersion
	}

	opts := []proton.Option{
		proton.WithHostURL(hostURL),
		proton.WithAppVersion(appVersion),
		proton.WithRetryCount(3),
		proton.WithPanicHandler(async.NoopPanicHandler{}),
	}

	var transport http.RoundTripper = http.DefaultTransport
	if insecureTLS {
		transport = proton.InsecureTransport()
		opts = append(opts, proton.WithTransport(transport))
	}

	rootCtx, rootCancel := context.WithCancel(context.Background())

	return &Session{
		manager:    proton.New(opts...),
		httpClient: &http.Client{Transport: transport, Timeout: defaultTimeout},
		hostURL:    strings.TrimRight(hostURL, "/"),
		appVersion: appVersion,
		rootCtx:    rootCtx,
		rootCancel: rootCancel,
	}
}

func (s *Session) attachClient(c *proton.Client, auth proton.Auth) {
	s.mu.Lock()
	s.client = c
	s.uid = auth.UID
	s.accessToken = auth.AccessToken
	s.refreshToken = auth.RefreshToken
	s.passwordMode = auth.PasswordMode
	s.deauthed = false
	s.mu.Unlock()

	c.AddAuthHandler(func(refreshed proton.Auth) {
		s.mu.Lock()
		if refreshed.UID != "" {
			s.uid = refreshed.UID
		}
		if refreshed.AccessToken != "" {
			s.accessToken = refreshed.AccessToken
		}
		if refreshed.RefreshToken != "" {
			s.refreshToken = refreshed.RefreshToken
		}
		s.mu.Unlock()
	})

	c.AddDeauthHandler(func() {
		s.mu.Lock()
		s.deauthed = true
		s.mu.Unlock()
	})
}

func (s *Session) latestTokens() AuthTokens {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return AuthTokens{
		UID:          s.uid,
		AccessToken:  s.accessToken,
		RefreshToken: s.refreshToken,
	}
}

func (s *Session) clearPendingPassword() {
	s.mu.Lock()
	defer s.mu.Unlock()
	for i := range s.pendingPassword {
		s.pendingPassword[i] = 0
	}
	s.pendingPassword = nil
}

func (s *Session) cancelPoll() {
	s.pollMu.Lock()
	cancel := s.pollCancel
	s.pollCancel = nil
	s.pollMu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (s *Session) close(logout bool) {
	s.cancelPoll()
	s.rootCancel()

	s.mu.Lock()
	client := s.client
	manager := s.manager
	userKR := s.userKR
	addrKRs := s.addrKRs
	s.userKR = nil
	s.addrKRs = nil
	s.client = nil
	s.manager = nil
	for i := range s.pendingPassword {
		s.pendingPassword[i] = 0
	}
	s.pendingPassword = nil
	for i := range s.saltedKeyPass {
		s.saltedKeyPass[i] = 0
	}
	s.saltedKeyPass = nil
	s.unlocked = false
	s.mu.Unlock()

	if logout && client != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		_ = client.AuthDelete(ctx)
		cancel()
	}
	if client != nil {
		client.Close()
	}
	if manager != nil {
		manager.Close()
	}
	if userKR != nil {
		userKR.ClearPrivateParams()
	}
	for _, kr := range addrKRs {
		if kr != nil {
			kr.ClearPrivateParams()
		}
	}
}

func (s *Session) requestCtx(timeout time.Duration) (context.Context, context.CancelFunc) {
	if timeout <= 0 {
		timeout = defaultTimeout
	}
	return context.WithTimeout(s.rootCtx, timeout)
}

func (s *Session) keyRingForAddress(addressID string) (*crypto.KeyRing, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return nil, errors.New("proton session keys are not unlocked")
	}
	if kr, ok := s.addrKRs[addressID]; ok && kr != nil {
		return kr, nil
	}
	if kr, ok := s.addrKRs[s.primaryAddr.ID]; ok && kr != nil {
		return kr, nil
	}
	for _, kr := range s.addrKRs {
		if kr != nil {
			return kr, nil
		}
	}
	return nil, errors.New("no unlocked address keyring available")
}

func (s *Session) findAddressByEmail(email string) (proton.Address, *crypto.KeyRing, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if !s.unlocked {
		return proton.Address{}, nil, errors.New("proton session keys are not unlocked")
	}
	normalized := strings.ToLower(strings.TrimSpace(email))
	if normalized != "" {
		for _, addr := range s.addresses {
			if strings.ToLower(addr.Email) == normalized {
				if kr := s.addrKRs[addr.ID]; kr != nil {
					return addr, kr, nil
				}
			}
		}
	}
	if kr := s.addrKRs[s.primaryAddr.ID]; kr != nil {
		return s.primaryAddr, kr, nil
	}
	return proton.Address{}, nil, errors.New("no sending address keyring available")
}

// Global handle registry.
type sessionRegistry struct {
	mu       sync.RWMutex
	sessions map[uint64]*Session
	nextID   atomic.Uint64
}

var registry = &sessionRegistry{
	sessions: make(map[uint64]*Session),
}

func (r *sessionRegistry) put(s *Session) uint64 {
	id := r.nextID.Add(1)
	r.mu.Lock()
	r.sessions[id] = s
	r.mu.Unlock()
	return id
}

func (r *sessionRegistry) get(id uint64) (*Session, error) {
	r.mu.RLock()
	s, ok := r.sessions[id]
	r.mu.RUnlock()
	if !ok || s == nil {
		return nil, fmt.Errorf("unknown session handle %d", id)
	}
	return s, nil
}

func (r *sessionRegistry) remove(id uint64) *Session {
	r.mu.Lock()
	s := r.sessions[id]
	delete(r.sessions, id)
	r.mu.Unlock()
	return s
}

func encodeOK(data any) string {
	b, err := json.Marshal(Envelope{OK: true, Data: data})
	if err != nil {
		return `{"ok":false,"error":{"kind":"internal","detail":"failed to serialize response"}}`
	}
	return string(b)
}

func encodeErr(err error) string {
	b, marshalErr := json.Marshal(Envelope{OK: false, Error: classifyError(err)})
	if marshalErr != nil {
		return `{"ok":false,"error":{"kind":"internal","detail":"failed to serialize error"}}`
	}
	return string(b)
}

func encodeTypedErr(kind, detail string) string {
	b, err := json.Marshal(Envelope{
		OK:    false,
		Error: &BridgeErr{Kind: kind, Detail: detail},
	})
	if err != nil {
		return `{"ok":false,"error":{"kind":"internal","detail":"failed to serialize error"}}`
	}
	return string(b)
}

func classifyError(err error) *BridgeErr {
	if err == nil {
		return &BridgeErr{Kind: "internal", Detail: "unknown error"}
	}

	if errors.Is(err, context.Canceled) {
		return &BridgeErr{Kind: "cancelled", Detail: err.Error()}
	}

	var apiErr *proton.APIError
	if errors.As(err, &apiErr) {
		if apiErr.IsHVError() {
			var hv *HVDetails
			if parsed, hvErr := apiErr.GetHVDetails(); hvErr == nil && parsed != nil {
				hv = &HVDetails{
					Methods: parsed.Methods,
					Token:   parsed.Token,
				}
			}
			return &BridgeErr{
				Kind:   "human_verification",
				Code:   int(apiErr.Code),
				Status: apiErr.Status,
				Detail: apiErr.Message,
				HV:     hv,
			}
		}

		kind := "api"
		switch {
		case apiErr.Code == proton.PasswordWrong,
			apiErr.Code == proton.UsernameInvalid,
			apiErr.Code == proton.AuthRefreshTokenInvalid,
			apiErr.Status == http.StatusUnauthorized:
			kind = "auth"
		case apiErr.Status == http.StatusNotFound:
			kind = "missing"
		}

		detail := apiErr.Message
		if detail == "" {
			detail = apiErr.Error()
		}
		return &BridgeErr{
			Kind:   kind,
			Code:   int(apiErr.Code),
			Status: apiErr.Status,
			Detail: detail,
		}
	}

	var netErr *proton.NetError
	if errors.As(err, &netErr) {
		return &BridgeErr{Kind: "network", Detail: netErr.Error()}
	}

	var opErr *net.OpError
	if errors.As(err, &opErr) || errors.Is(err, context.DeadlineExceeded) {
		return &BridgeErr{Kind: "network", Detail: err.Error()}
	}

	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "de-auth") || strings.Contains(lower, "invalid refresh") {
		return &BridgeErr{Kind: "auth", Detail: err.Error()}
	}

	return &BridgeErr{Kind: "api", Detail: err.Error()}
}

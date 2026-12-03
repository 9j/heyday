package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"strings"

	"github.com/ProtonMail/gluon/async"
	"github.com/ProtonMail/go-proton-api"
	"github.com/ProtonMail/gopenpgp/v2/crypto"
)

type LoginReq struct {
	Username    string `json:"username"`
	Password    string `json:"password"`
	HVToken     string `json:"hvToken,omitempty"`
	HVMethod    string `json:"hvMethod,omitempty"`
	HostURL     string `json:"hostURL,omitempty"`
	AppVersion  string `json:"appVersion,omitempty"`
	InsecureTLS bool   `json:"insecureTLS,omitempty"`
}

type LoginRes struct {
	Status  string       `json:"status"` // "ready" | "two_factor_required" | "mailbox_password_required"
	Handle  uint64       `json:"handle"`
	Session *SessionInfo `json:"session,omitempty"`
}

type Submit2FAReq struct {
	Code string `json:"code"`
}

type SubmitMailboxPasswordReq struct {
	MailboxPassword string `json:"mailboxPassword"`
}

type ResumeReq struct {
	UID           string `json:"uid"`
	AccessToken   string `json:"accessToken"`
	RefreshToken  string `json:"refreshToken"`
	SaltedKeyPass string `json:"saltedKeyPass"`
	HostURL       string `json:"hostURL,omitempty"`
	AppVersion    string `json:"appVersion,omitempty"`
	InsecureTLS   bool   `json:"insecureTLS,omitempty"`
}

func doLogin(req LoginReq) (LoginRes, error) {
	username := strings.TrimSpace(req.Username)
	if username == "" || req.Password == "" {
		return LoginRes{}, errors.New("username and password are required")
	}

	s := newSession(req.HostURL, req.AppVersion, req.InsecureTLS)
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	var hv *proton.APIHVDetails
	if req.HVToken != "" {
		method := req.HVMethod
		if method == "" {
			method = "captcha"
		}
		hv = &proton.APIHVDetails{
			Methods: []string{method},
			Token:   req.HVToken,
		}
	}

	passwordBytes := []byte(req.Password)
	client, auth, err := s.manager.NewClientWithLoginWithHVToken(ctx, username, passwordBytes, hv)
	if err != nil {
		s.close(false)
		return LoginRes{}, err
	}

	s.attachClient(client, auth)
	s.mu.Lock()
	s.pendingPassword = append([]byte(nil), passwordBytes...)
	s.mu.Unlock()

	if auth.TwoFA.Enabled&proton.HasTOTP != 0 {
		handle := registry.put(s)
		return LoginRes{
			Status: "two_factor_required",
			Handle: handle,
		}, nil
	}

	if auth.TwoFA.Enabled != 0 {
		s.close(true)
		return LoginRes{}, errors.New("this account requires a hardware security key (FIDO2), which is not yet supported")
	}

	return finishPost2FALogin(ctx, s, 0)
}

func doSubmit2FA(handle uint64, req Submit2FAReq) (LoginRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return LoginRes{}, err
	}

	code := strings.TrimSpace(req.Code)
	if code == "" {
		return LoginRes{}, errors.New("two-factor code is required")
	}

	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return LoginRes{}, errors.New("session is closed")
	}

	if err := client.Auth2FA(ctx, proton.Auth2FAReq{TwoFactorCode: code}); err != nil {
		return LoginRes{}, err
	}

	return finishPost2FALogin(ctx, s, handle)
}

func finishPost2FALogin(ctx context.Context, s *Session, existingHandle uint64) (LoginRes, error) {
	s.mu.RLock()
	mode := s.passwordMode
	pass := append([]byte(nil), s.pendingPassword...)
	s.mu.RUnlock()

	if mode == proton.TwoPasswordMode {
		s.clearPendingPassword()
		handle := existingHandle
		if handle == 0 {
			handle = registry.put(s)
		}
		return LoginRes{
			Status: "mailbox_password_required",
			Handle: handle,
		}, nil
	}

	info, err := unlockWithRawPassword(ctx, s, pass)
	s.clearPendingPassword()
	if err != nil {
		if existingHandle == 0 {
			s.close(true)
		}
		return LoginRes{}, err
	}

	handle := existingHandle
	if handle == 0 {
		handle = registry.put(s)
	}
	return LoginRes{
		Status:  "ready",
		Handle:  handle,
		Session: info,
	}, nil
}

func doSubmitMailboxPassword(handle uint64, req SubmitMailboxPasswordReq) (LoginRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return LoginRes{}, err
	}
	if req.MailboxPassword == "" {
		return LoginRes{}, errors.New("mailbox password is required")
	}

	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	info, err := unlockWithRawPassword(ctx, s, []byte(req.MailboxPassword))
	if err != nil {
		return LoginRes{}, err
	}

	return LoginRes{
		Status:  "ready",
		Handle:  handle,
		Session: info,
	}, nil
}

func doResume(req ResumeReq) (LoginRes, error) {
	if req.UID == "" || req.RefreshToken == "" || req.SaltedKeyPass == "" {
		return LoginRes{}, errors.New("saved Proton session credentials are incomplete")
	}

	saltedKeyPass, err := base64.StdEncoding.DecodeString(req.SaltedKeyPass)
	if err != nil {
		return LoginRes{}, fmt.Errorf("invalid saved key passphrase: %w", err)
	}

	s := newSession(req.HostURL, req.AppVersion, req.InsecureTLS)
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	var client *proton.Client
	var auth proton.Auth

	if req.AccessToken != "" {
		client = s.manager.NewClient(req.UID, req.AccessToken, req.RefreshToken)
		auth = proton.Auth{
			UID:          req.UID,
			AccessToken:  req.AccessToken,
			RefreshToken: req.RefreshToken,
		}
		s.attachClient(client, auth)

		info, unlockErr := unlockWithSaltedKeyPass(ctx, s, saltedKeyPass)
		if unlockErr == nil {
			handle := registry.put(s)
			return LoginRes{Status: "ready", Handle: handle, Session: info}, nil
		}

		// If the access token failed without auto-refreshing, fall back to explicit refresh.
		s.mu.RLock()
		deauthed := s.deauthed
		s.mu.RUnlock()
		if deauthed {
			s.close(false)
			return LoginRes{}, unlockErr
		}
	}

	refreshedClient, refreshedAuth, err := s.manager.NewClientWithRefresh(ctx, req.UID, req.RefreshToken)
	if err != nil {
		s.close(false)
		return LoginRes{}, err
	}

	s.attachClient(refreshedClient, refreshedAuth)
	info, err := unlockWithSaltedKeyPass(ctx, s, saltedKeyPass)
	if err != nil {
		s.close(false)
		return LoginRes{}, err
	}

	handle := registry.put(s)
	return LoginRes{Status: "ready", Handle: handle, Session: info}, nil
}

func unlockWithRawPassword(ctx context.Context, s *Session, rawPassword []byte) (*SessionInfo, error) {
	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return nil, errors.New("session is closed")
	}

	user, err := client.GetUser(ctx)
	if err != nil {
		return nil, err
	}
	if len(user.Keys) == 0 {
		return nil, errors.New("account has no encryption keys")
	}

	salts, err := client.GetSalts(ctx)
	if err != nil {
		return nil, err
	}

	primaryKey := user.Keys.Primary()
	saltedKeyPass, err := salts.SaltForKey(rawPassword, primaryKey.ID)
	if err != nil {
		return nil, err
	}

	return unlockUserAndAddresses(ctx, s, user, saltedKeyPass)
}

func unlockWithSaltedKeyPass(ctx context.Context, s *Session, saltedKeyPass []byte) (*SessionInfo, error) {
	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return nil, errors.New("session is closed")
	}

	user, err := client.GetUser(ctx)
	if err != nil {
		return nil, err
	}

	return unlockUserAndAddresses(ctx, s, user, saltedKeyPass)
}

func unlockUserAndAddresses(ctx context.Context, s *Session, user proton.User, saltedKeyPass []byte) (*SessionInfo, error) {
	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return nil, errors.New("session is closed")
	}

	addresses, err := client.GetAddresses(ctx)
	if err != nil {
		return nil, err
	}

	userKR, addrKRs, err := proton.Unlock(user, addresses, saltedKeyPass, async.NoopPanicHandler{})
	if err != nil {
		return nil, &proton.APIError{
			Status:  401,
			Code:    proton.PasswordWrong,
			Message: fmt.Sprintf("could not unlock mailbox encryption keys: %v", err),
		}
	}

	primaryAddr := pickPrimaryAddress(addresses, addrKRs)
	if primaryAddr.Email == "" {
		primaryAddr.Email = user.Email
		primaryAddr.DisplayName = user.DisplayName
	}

	s.mu.Lock()
	s.user = user
	s.addresses = addresses
	s.userKR = userKR
	s.addrKRs = addrKRs
	s.primaryAddr = primaryAddr
	s.saltedKeyPass = append([]byte(nil), saltedKeyPass...)
	s.unlocked = true
	tokens := AuthTokens{
		UID:          s.uid,
		AccessToken:  s.accessToken,
		RefreshToken: s.refreshToken,
	}
	s.mu.Unlock()

	addrInfos := make([]AddressInfo, 0, len(addresses))
	for _, a := range addresses {
		addrInfos = append(addrInfos, AddressInfo{
			ID:          a.ID,
			Email:       a.Email,
			DisplayName: a.DisplayName,
			Order:       a.Order,
			Send:        bool(a.Send),
			Receive:     bool(a.Receive),
			Enabled:     a.Status == proton.AddressStatusEnabled,
		})
	}

	displayName := primaryAddr.DisplayName
	if displayName == "" {
		displayName = user.DisplayName
	}
	if displayName == "" {
		displayName = user.Name
	}

	return &SessionInfo{
		UID:            tokens.UID,
		AccessToken:    tokens.AccessToken,
		RefreshToken:   tokens.RefreshToken,
		SaltedKeyPass:  base64.StdEncoding.EncodeToString(saltedKeyPass),
		PrimaryAddress: primaryAddr.Email,
		DisplayName:    displayName,
		Addresses:      addrInfos,
	}, nil
}

func pickPrimaryAddress(addresses []proton.Address, addrKRs map[string]*crypto.KeyRing) proton.Address {
	for _, a := range addresses {
		if a.Status == proton.AddressStatusEnabled && bool(a.Send) && addrKRs[a.ID] != nil {
			return a
		}
	}
	for _, a := range addresses {
		if a.Status == proton.AddressStatusEnabled && addrKRs[a.ID] != nil {
			return a
		}
	}
	for _, a := range addresses {
		if addrKRs[a.ID] != nil {
			return a
		}
	}
	if len(addresses) > 0 {
		return addresses[0]
	}
	return proton.Address{}
}

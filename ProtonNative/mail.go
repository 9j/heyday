package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/mail"
	"strings"
	"sync"
	"time"

	"github.com/ProtonMail/gluon/rfc822"
	"github.com/ProtonMail/go-proton-api"
	"github.com/ProtonMail/gopenpgp/v2/crypto"
)

// MARK: - Labels

type LabelDTO struct {
	ID       string   `json:"id"`
	ParentID string   `json:"parentId"`
	Name     string   `json:"name"`
	Path     []string `json:"path"`
	Type     int      `json:"type"` // 1 = Label, 3 = Folder
}

type CreateLabelRequest struct {
	Name     string `json:"name"`
	ParentID string `json:"parentId,omitempty"`
	IsFolder bool   `json:"isFolder"`
	Color    string `json:"color,omitempty"`
}

func doGetLabels(handle uint64) ([]LabelDTO, error) {
	s, err := registry.get(handle)
	if err != nil {
		return nil, err
	}
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return nil, errors.New("session is closed")
	}

	labels, err := client.GetLabels(ctx, proton.LabelTypeFolder, proton.LabelTypeLabel)
	if err != nil {
		return nil, err
	}

	out := make([]LabelDTO, 0, len(labels))
	for _, l := range labels {
		out = append(out, LabelDTO{
			ID:       l.ID,
			ParentID: l.ParentID,
			Name:     l.Name,
			Path:     l.Path,
			Type:     int(l.Type),
		})
	}
	return out, nil
}

func doCreateLabel(handle uint64, req CreateLabelRequest) (LabelDTO, error) {
	s, err := registry.get(handle)
	if err != nil {
		return LabelDTO{}, err
	}
	name := strings.TrimSpace(req.Name)
	if name == "" {
		return LabelDTO{}, errors.New("label name is required")
	}
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return LabelDTO{}, errors.New("session is closed")
	}

	labelType := proton.LabelTypeLabel
	if req.IsFolder {
		labelType = proton.LabelTypeFolder
	}
	color := req.Color
	if color == "" {
		color = "#657ee4"
	}

	created, err := client.CreateLabel(ctx, proton.CreateLabelReq{
		Name:     name,
		Color:    color,
		Type:     labelType,
		ParentID: req.ParentID,
	})
	if err != nil {
		return LabelDTO{}, err
	}

	return LabelDTO{
		ID:       created.ID,
		ParentID: created.ParentID,
		Name:     created.Name,
		Path:     created.Path,
		Type:     int(created.Type),
	}, nil
}

// MARK: - Message listing & search

type EmailAddrDTO struct {
	Name    string `json:"name"`
	Address string `json:"address"`
}

type MessageMetaDTO struct {
	ID             string         `json:"id"`
	ConversationID string         `json:"conversationId"`
	AddressID      string         `json:"addressId"`
	LabelIDs       []string       `json:"labelIds"`
	ExternalID     string         `json:"externalId"`
	Subject        string         `json:"subject"`
	Sender         *EmailAddrDTO  `json:"sender,omitempty"`
	ToList         []EmailAddrDTO `json:"toList"`
	CCList         []EmailAddrDTO `json:"ccList"`
	Time           int64          `json:"time"`
	Size           int            `json:"size"`
	Unread         bool           `json:"unread"`
	NumAttachments int            `json:"numAttachments"`
}

type ListMessagesReq struct {
	LabelID    string `json:"labelId,omitempty"`
	EndID      string `json:"endId,omitempty"`
	Keyword    string `json:"keyword,omitempty"`
	ExternalID string `json:"externalId,omitempty"`
	Page       int    `json:"page,omitempty"`
	PageSize   int    `json:"pageSize,omitempty"`
	Desc       bool   `json:"desc"`
}

type ListMessagesRes struct {
	Messages []MessageMetaDTO `json:"messages"`
	Total    int              `json:"total"`
}

type rawMailAddr struct {
	Name    string `json:"Name"`
	Address string `json:"Address"`
}

type rawMessageMeta struct {
	ID             string        `json:"ID"`
	ConversationID string        `json:"ConversationID"`
	AddressID      string        `json:"AddressID"`
	LabelIDs       []string      `json:"LabelIDs"`
	ExternalID     string        `json:"ExternalID"`
	Subject        string        `json:"Subject"`
	Sender         *rawMailAddr  `json:"Sender"`
	ToList         []rawMailAddr `json:"ToList"`
	CCList         []rawMailAddr `json:"CCList"`
	Time           int64         `json:"Time"`
	Size           int           `json:"Size"`
	Unread         proton.Bool   `json:"Unread"`
	NumAttachments int           `json:"NumAttachments"`
}

// doListMessages calls Proton's `/mail/v4/messages` directly so we decode
// `ConversationID` for accurate threading and support `Keyword` search.
func doListMessages(handle uint64, req ListMessagesReq) (ListMessagesRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return ListMessagesRes{}, err
	}
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	pageSize := req.PageSize
	if pageSize <= 0 {
		pageSize = 50
	}
	if pageSize > 150 {
		pageSize = 150
	}

	body := map[string]any{
		"Page":     req.Page,
		"PageSize": pageSize,
		"Sort":     "Time",
		"Desc":     proton.Bool(req.Desc),
	}
	if req.LabelID != "" {
		body["LabelID"] = req.LabelID
	}
	if req.EndID != "" {
		body["EndID"] = req.EndID
	}
	if req.Keyword != "" {
		body["Keyword"] = req.Keyword
	}
	if req.ExternalID != "" {
		body["ExternalID"] = req.ExternalID
	}

	var rawRes struct {
		Total    int              `json:"Total"`
		Messages []rawMessageMeta `json:"Messages"`
		Stale    proton.Bool      `json:"Stale"`
	}

	for attempt := 0; attempt < 3; attempt++ {
		if err := s.doDirectJSON(ctx, http.MethodPost, "/mail/v4/messages", map[string]string{
			"X-HTTP-Method-Override": "GET",
		}, body, &rawRes); err != nil {
			return ListMessagesRes{}, err
		}
		if !rawRes.Stale {
			break
		}
	}

	out := make([]MessageMetaDTO, 0, len(rawRes.Messages))
	for _, m := range rawRes.Messages {
		var sender *EmailAddrDTO
		if m.Sender != nil {
			sender = &EmailAddrDTO{Name: m.Sender.Name, Address: m.Sender.Address}
		}
		toList := make([]EmailAddrDTO, 0, len(m.ToList))
		for _, a := range m.ToList {
			toList = append(toList, EmailAddrDTO{Name: a.Name, Address: a.Address})
		}
		ccList := make([]EmailAddrDTO, 0, len(m.CCList))
		for _, a := range m.CCList {
			ccList = append(ccList, EmailAddrDTO{Name: a.Name, Address: a.Address})
		}
		out = append(out, MessageMetaDTO{
			ID:             m.ID,
			ConversationID: m.ConversationID,
			AddressID:      m.AddressID,
			LabelIDs:       m.LabelIDs,
			ExternalID:     m.ExternalID,
			Subject:        m.Subject,
			Sender:         sender,
			ToList:         toList,
			CCList:         ccList,
			Time:           m.Time,
			Size:           m.Size,
			Unread:         bool(m.Unread),
			NumAttachments: m.NumAttachments,
		})
	}

	return ListMessagesRes{
		Messages: out,
		Total:    rawRes.Total,
	}, nil
}

// doDirectJSON executes an authenticated Proton API call using the session's
// current access token and transparently triggers go-proton-api's refresh flow on 401.
func (s *Session) doDirectJSON(
	ctx context.Context,
	method string,
	path string,
	extraHeaders map[string]string,
	reqBody any,
	out any,
) error {
	payload, err := json.Marshal(reqBody)
	if err != nil {
		return err
	}

	for attempt := 0; attempt < 2; attempt++ {
		tokens := s.latestTokens()
		req, err := http.NewRequestWithContext(ctx, method, s.hostURL+path, bytes.NewReader(payload))
		if err != nil {
			return err
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Accept", "application/json")
		req.Header.Set("x-pm-appversion", s.appVersion)
		if tokens.UID != "" {
			req.Header.Set("x-pm-uid", tokens.UID)
		}
		if tokens.AccessToken != "" {
			req.Header.Set("Authorization", "Bearer "+tokens.AccessToken)
		}
		for k, v := range extraHeaders {
			req.Header.Set(k, v)
		}

		resp, err := s.httpClient.Do(req)
		if err != nil {
			return err
		}
		raw, readErr := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if readErr != nil {
			return readErr
		}

		if resp.StatusCode == http.StatusUnauthorized && attempt == 0 {
			// Trigger go-proton-api's built-in 401 refresh & AuthHandler update.
			s.mu.RLock()
			client := s.client
			s.mu.RUnlock()
			if client != nil {
				if _, refreshErr := client.GetUser(ctx); refreshErr == nil {
					continue
				} else {
					return refreshErr
				}
			}
		}

		if resp.StatusCode >= 400 {
			apiErr := &proton.APIError{Status: resp.StatusCode}
			if jsonErr := json.Unmarshal(raw, apiErr); jsonErr != nil || (apiErr.Message == "" && apiErr.Code == 0) {
				apiErr.Message = resp.Status
			}
			return apiErr
		}

		if out != nil {
			if err := json.Unmarshal(raw, out); err != nil {
				return err
			}
		}
		return nil
	}
	return errors.New("request failed after auth refresh retry")
}

// MARK: - Full decrypted RFC 822 fetch

type GetMessageReq struct {
	MessageID string `json:"messageId"`
}

type GetMessageRes struct {
	ID         string `json:"id"`
	Time       int64  `json:"time"`
	Unread     bool   `json:"unread"`
	RFC822B64  string `json:"rfc822Base64"`
	ExternalID string `json:"externalId"`
}

func doGetMessageRFC822(handle uint64, req GetMessageReq) (GetMessageRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return GetMessageRes{}, err
	}
	if req.MessageID == "" {
		return GetMessageRes{}, errors.New("messageId is required")
	}

	ctx, cancel := s.requestCtx(90 * time.Second)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return GetMessageRes{}, errors.New("session is closed")
	}

	msg, err := client.GetMessage(ctx, req.MessageID)
	if err != nil {
		return GetMessageRes{}, err
	}

	kr, err := s.keyRingForAddress(msg.AddressID)
	if err != nil {
		return GetMessageRes{}, err
	}

	attData := make(map[string][]byte, len(msg.Attachments))
	if len(msg.Attachments) > 0 && msg.MIMEType != rfc822.MultipartMixed {
		type attResult struct {
			id   string
			data []byte
			err  error
		}
		results := make(chan attResult, len(msg.Attachments))
		sem := make(chan struct{}, 4)
		var wg sync.WaitGroup

		for _, att := range msg.Attachments {
			wg.Add(1)
			go func(attID string) {
				defer wg.Done()
				sem <- struct{}{}
				defer func() { <-sem }()

				var buf bytes.Buffer
				if dlErr := client.GetAttachmentInto(ctx, attID, &buf); dlErr != nil {
					results <- attResult{id: attID, err: dlErr}
					return
				}
				results <- attResult{id: attID, data: buf.Bytes()}
			}(att.ID)
		}
		wg.Wait()
		close(results)

		for res := range results {
			if res.err != nil {
				return GetMessageRes{}, res.err
			}
			attData[res.id] = res.data
		}
	}

	raw, err := proton.BuildRFC822(kr, msg, attData)
	if err != nil {
		return GetMessageRes{}, fmt.Errorf("failed to decrypt message %s: %w", req.MessageID, err)
	}

	return GetMessageRes{
		ID:         msg.ID,
		Time:       msg.Time,
		Unread:     bool(msg.Unread),
		RFC822B64:  base64.StdEncoding.EncodeToString(raw),
		ExternalID: msg.ExternalID,
	}, nil
}

// MARK: - Mutations (read, label, delete, import)

type SetReadReq struct {
	MessageIDs []string `json:"messageIds"`
	Read       bool     `json:"read"`
}

func doSetRead(handle uint64, req SetReadReq) error {
	if len(req.MessageIDs) == 0 {
		return nil
	}
	s, err := registry.get(handle)
	if err != nil {
		return err
	}
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return errors.New("session is closed")
	}

	if req.Read {
		return client.MarkMessagesRead(ctx, req.MessageIDs...)
	}
	return client.MarkMessagesUnread(ctx, req.MessageIDs...)
}

type LabelMessagesRequest struct {
	MessageIDs []string `json:"messageIds"`
	LabelID    string   `json:"labelId"`
	Add        bool     `json:"add"`
}

func doLabelMessages(handle uint64, req LabelMessagesRequest) error {
	if len(req.MessageIDs) == 0 {
		return nil
	}
	s, err := registry.get(handle)
	if err != nil {
		return err
	}
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return errors.New("session is closed")
	}

	if req.Add {
		return client.LabelMessages(ctx, req.MessageIDs, req.LabelID)
	}
	return client.UnlabelMessages(ctx, req.MessageIDs, req.LabelID)
}

type DeleteMessagesReq struct {
	MessageIDs []string `json:"messageIds"`
}

func doDeleteMessages(handle uint64, req DeleteMessagesReq) error {
	if len(req.MessageIDs) == 0 {
		return nil
	}
	s, err := registry.get(handle)
	if err != nil {
		return err
	}
	ctx, cancel := s.requestCtx(defaultTimeout)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return errors.New("session is closed")
	}

	return client.DeleteMessage(ctx, req.MessageIDs...)
}

type ImportMessageReq struct {
	LabelIDs   []string `json:"labelIds"`
	RFC822B64  string   `json:"rfc822Base64"`
	Unread     bool     `json:"unread"`
	FromEmail  string   `json:"fromEmail,omitempty"`
}

type ImportMessageRes struct {
	MessageID string `json:"messageId"`
}

func doImportMessage(handle uint64, req ImportMessageReq) (ImportMessageRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return ImportMessageRes{}, err
	}
	raw, err := base64.StdEncoding.DecodeString(req.RFC822B64)
	if err != nil {
		return ImportMessageRes{}, fmt.Errorf("invalid base64 message payload: %w", err)
	}

	addr, addrKR, err := s.findAddressByEmail(req.FromEmail)
	if err != nil {
		return ImportMessageRes{}, err
	}

	ctx, cancel := s.requestCtx(60 * time.Second)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return ImportMessageRes{}, errors.New("session is closed")
	}

	str, err := client.ImportMessages(ctx, addrKR, 1, 1, proton.ImportReq{
		Metadata: proton.ImportMetadata{
			AddressID: addr.ID,
			LabelIDs:  req.LabelIDs,
			Unread:    proton.Bool(req.Unread),
			Flags:     proton.MessageFlagReceived | proton.MessageFlagImported,
		},
		Message: raw,
	})
	if err != nil {
		return ImportMessageRes{}, err
	}

	res, err := str.Next(ctx)
	if err != nil {
		return ImportMessageRes{}, err
	}

	return ImportMessageRes{MessageID: res.MessageID}, nil
}

// MARK: - Send mail (E2EE for Proton recipients + clear for external)

type SendAttachmentDTO struct {
	Filename    string `json:"filename"`
	MIMEType    string `json:"mimeType"`
	ContentB64  string `json:"contentBase64"`
	Disposition string `json:"disposition,omitempty"`
	ContentID   string `json:"contentId,omitempty"`
}

type SendMessageReq struct {
	From        EmailAddrDTO        `json:"from"`
	To          []EmailAddrDTO      `json:"to"`
	CC          []EmailAddrDTO      `json:"cc,omitempty"`
	BCC         []EmailAddrDTO      `json:"bcc,omitempty"`
	Subject     string              `json:"subject"`
	HTMLBody    string              `json:"htmlBody"`
	TextBody    string              `json:"textBody"`
	ParentID    string              `json:"parentId,omitempty"`
	ExternalID  string              `json:"externalId,omitempty"`
	Attachments []SendAttachmentDTO `json:"attachments,omitempty"`
}

type SendMessageRes struct {
	MessageID string `json:"messageId"`
}

func doSendMessage(handle uint64, req SendMessageReq) (SendMessageRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return SendMessageRes{}, err
	}

	addr, addrKR, err := s.findAddressByEmail(req.From.Address)
	if err != nil {
		return SendMessageRes{}, err
	}

	ctx, cancel := s.requestCtx(90 * time.Second)
	defer cancel()

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return SendMessageRes{}, errors.New("session is closed")
	}

	senderName := req.From.Name
	if senderName == "" {
		senderName = addr.DisplayName
	}

	body := req.HTMLBody
	mimeType := rfc822.TextHTML
	if strings.TrimSpace(body) == "" {
		body = req.TextBody
		mimeType = rfc822.TextPlain
	}

	draftReq := proton.CreateDraftReq{
		Message: proton.DraftTemplate{
			Subject:    req.Subject,
			Sender:     &mail.Address{Name: senderName, Address: addr.Email},
			ToList:     toMailAddrs(req.To),
			CCList:     toMailAddrs(req.CC),
			BCCList:    toMailAddrs(req.BCC),
			Body:       body,
			MIMEType:   mimeType,
			ExternalID: strings.Trim(req.ExternalID, "<>"),
		},
		AttachmentKeyPackets: []string{},
		ParentID:             req.ParentID,
	}
	if req.ParentID != "" {
		draftReq.Action = proton.ReplyAction
	}

	draft, err := client.CreateDraft(ctx, addrKR, draftReq)
	if err != nil && req.ParentID != "" {
		// If Proton rejects ParentID (e.g. parent moved/deleted or mismatched reply state),
		// retry creating the draft without ParentID so the reply still goes through.
		draftReq.ParentID = ""
		draft, err = client.CreateDraft(ctx, addrKR, draftReq)
	}
	if err != nil {
		return SendMessageRes{}, err
	}

	cleanupDraft := func() {
		cleanCtx, cleanCancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cleanCancel()
		_ = client.DeleteMessage(cleanCtx, draft.ID)
	}

	attKeys := make(map[string]*crypto.SessionKey, len(req.Attachments))
	for _, att := range req.Attachments {
		data, decErr := base64.StdEncoding.DecodeString(att.ContentB64)
		if decErr != nil {
			return SendMessageRes{}, fmt.Errorf("invalid attachment data for %s: %w", att.Filename, decErr)
		}
		disp := proton.AttachmentDisposition
		if att.Disposition == string(proton.InlineDisposition) {
			disp = proton.InlineDisposition
		}
		mt := rfc822.MIMEType(att.MIMEType)
		if mt == "" {
			mt = "application/octet-stream"
		}
		uploaded, upErr := client.UploadAttachment(ctx, addrKR, proton.CreateAttachmentReq{
			MessageID:   draft.ID,
			Filename:    att.Filename,
			MIMEType:    mt,
			Disposition: disp,
			ContentID:   att.ContentID,
			Body:        data,
		})
		if upErr != nil {
			return SendMessageRes{}, upErr
		}
		keyPacket, kpErr := base64.StdEncoding.DecodeString(uploaded.KeyPackets)
		if kpErr != nil {
			return SendMessageRes{}, kpErr
		}
		sessionKey, skErr := addrKR.DecryptSessionKey(keyPacket)
		if skErr != nil {
			return SendMessageRes{}, skErr
		}
		attKeys[uploaded.ID] = sessionKey
	}

	// Build send preferences for every unique recipient (To + CC + BCC).
	allRecipients := make([]string, 0, len(req.To)+len(req.CC)+len(req.BCC))
	seen := make(map[string]struct{})
	for _, list := range [][]EmailAddrDTO{req.To, req.CC, req.BCC} {
		for _, r := range list {
			email := strings.TrimSpace(r.Address)
			key := strings.ToLower(email)
			if email == "" {
				continue
			}
			if _, exists := seen[key]; exists {
				continue
			}
			seen[key] = struct{}{}
			allRecipients = append(allRecipients, email)
		}
	}

	if len(allRecipients) == 0 {
		return SendMessageRes{}, errors.New("at least one recipient is required")
	}

	prefs := make(map[string]proton.SendPreferences, len(allRecipients))
	for _, email := range allRecipients {
		pubKeys, recipientType, keyErr := client.GetPublicKeys(ctx, email)
		prefs[email] = buildSendPreference(pubKeys, recipientType, keyErr, mimeType)
	}

	signingKR, err := addrKR.FirstKey()
	if err != nil {
		cleanupDraft()
		return SendMessageRes{}, fmt.Errorf("failed to select primary sending key: %w", err)
	}

	var sendReq proton.SendDraftReq
	if err := sendReq.AddTextPackage(signingKR, body, mimeType, prefs, attKeys); err != nil {
		cleanupDraft()
		return SendMessageRes{}, err
	}

	sent, err := client.SendDraft(ctx, draft.ID, sendReq)
	if err != nil {
		cleanupDraft()
		return SendMessageRes{}, err
	}

	return SendMessageRes{MessageID: sent.ID}, nil
}

func buildSendPreference(
	pubKeys proton.PublicKeys,
	recipientType proton.RecipientType,
	lookupErr error,
	mimeType rfc822.MIMEType,
) proton.SendPreferences {
	if lookupErr == nil && recipientType == proton.RecipientTypeInternal && len(pubKeys) > 0 {
		if pubKR, err := primaryEncryptionKeyRing(pubKeys); err == nil && pubKR != nil {
			return proton.SendPreferences{
				Encrypt:          true,
				PubKey:           pubKR,
				SignatureType:    proton.DetachedSignature,
				EncryptionScheme: proton.InternalScheme,
				MIMEType:         mimeType,
			}
		}
	}

	// External recipient (or no internal key): ClearScheme.
	// Note: go-proton-api forbids DetachedSignature on ClearScheme text/html.
	return proton.SendPreferences{
		Encrypt:          false,
		SignatureType:    proton.NoSignature,
		EncryptionScheme: proton.ClearScheme,
		MIMEType:         mimeType,
	}
}

func primaryEncryptionKeyRing(keys proton.PublicKeys) (*crypto.KeyRing, error) {
	// Prefer the first active key, falling back to the first parseable key.
	for _, k := range keys {
		if k.Flags&proton.KeyStateActive != 0 {
			pubKey, err := crypto.NewKeyFromArmored(k.PublicKey)
			if err == nil {
				return crypto.NewKeyRing(pubKey)
			}
		}
	}
	return keys.GetKeyRing()
}

func toMailAddrs(list []EmailAddrDTO) []*mail.Address {
	out := make([]*mail.Address, 0, len(list))
	for _, a := range list {
		if strings.TrimSpace(a.Address) == "" {
			continue
		}
		out = append(out, &mail.Address{Name: a.Name, Address: strings.TrimSpace(a.Address)})
	}
	return out
}

// MARK: - Event polling (powers waitForChange)

type PollEventsReq struct {
	LastEventID   string `json:"lastEventId,omitempty"`
	IntervalMS    int    `json:"intervalMs,omitempty"`
	MaxWaitMS     int    `json:"maxWaitMs,omitempty"`
}

type PollEventsRes struct {
	EventID         string   `json:"eventId"`
	HasChanges      bool     `json:"hasChanges"`
	ChangedLabelIDs []string `json:"changedLabelIds,omitempty"`
	RefreshAll      bool     `json:"refreshAll,omitempty"`
}

func doPollEvents(handle uint64, req PollEventsReq) (PollEventsRes, error) {
	s, err := registry.get(handle)
	if err != nil {
		return PollEventsRes{}, err
	}

	s.mu.RLock()
	client := s.client
	s.mu.RUnlock()
	if client == nil {
		return PollEventsRes{}, errors.New("session is closed")
	}

	interval := time.Duration(req.IntervalMS) * time.Millisecond
	if interval <= 0 {
		interval = 12 * time.Second
	}
	maxWait := time.Duration(req.MaxWaitMS) * time.Millisecond
	if maxWait <= 0 {
		maxWait = 5 * time.Minute
	}

	pollCtx, cancel := context.WithTimeout(s.rootCtx, maxWait)
	s.pollMu.Lock()
	if s.pollCancel != nil {
		s.pollCancel()
	}
	s.pollCancel = cancel
	s.pollMu.Unlock()
	defer func() {
		cancel()
		s.pollMu.Lock()
		s.pollCancel = nil
		s.pollMu.Unlock()
	}()

	lastEventID := req.LastEventID
	if lastEventID == "" {
		latest, err := client.GetLatestEventID(pollCtx)
		if err != nil {
			return PollEventsRes{}, err
		}
		lastEventID = latest
	}

	ticker := time.NewTicker(interval)
	defer ticker.Stop()

	for {
		select {
		case <-pollCtx.Done():
			if errors.Is(pollCtx.Err(), context.DeadlineExceeded) {
				return PollEventsRes{EventID: lastEventID, HasChanges: false}, nil
			}
			return PollEventsRes{}, pollCtx.Err()
		case <-ticker.C:
			events, _, err := client.GetEvent(pollCtx, lastEventID)
			if err != nil {
				return PollEventsRes{}, err
			}
			if len(events) == 0 {
				continue
			}

			latestID := events[len(events)-1].EventID
			if latestID == lastEventID {
				continue
			}
			lastEventID = latestID

			changedLabels := make(map[string]struct{})
			hasChanges := false
			refreshAll := false

			for _, evt := range events {
				if evt.Refresh != 0 {
					refreshAll = true
					hasChanges = true
				}
				if len(evt.Labels) > 0 {
					hasChanges = true
				}
				if len(evt.Messages) > 0 {
					hasChanges = true
					for _, me := range evt.Messages {
						for _, lid := range me.Message.LabelIDs {
							changedLabels[lid] = struct{}{}
						}
					}
				}
			}

			if hasChanges {
				labelList := make([]string, 0, len(changedLabels))
				for lid := range changedLabels {
					labelList = append(labelList, lid)
				}
				return PollEventsRes{
					EventID:         lastEventID,
					HasChanges:      true,
					ChangedLabelIDs: labelList,
					RefreshAll:      refreshAll,
				}, nil
			}
		}
	}
}

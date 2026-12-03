package main

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/ProtonMail/go-proton-api"
	"github.com/ProtonMail/go-proton-api/server"
)

func TestLoginResumeLabelsImportFetchAndSend(t *testing.T) {
	srv := server.New()
	defer srv.Close()

	_, _, err := srv.CreateUser("alice", []byte("correct-horse-battery"))
	if err != nil {
		t.Fatalf("CreateUser failed: %v", err)
	}

	// 1. Login via SRP
	loginRes, err := doLogin(LoginReq{
		Username:    "alice",
		Password:    "correct-horse-battery",
		HostURL:     srv.GetHostURL(),
		InsecureTLS: true,
	})
	if err != nil {
		t.Fatalf("doLogin failed: %v", err)
	}
	if loginRes.Status != "ready" || loginRes.Session == nil {
		t.Fatalf("unexpected login status: %+v", loginRes)
	}
	handle := loginRes.Handle
	defer func() {
		if s := registry.remove(handle); s != nil {
			s.close(false)
		}
	}()

	// 2. Create a Heyday folder and list labels
	folder, err := doCreateLabel(handle, CreateLabelRequest{
		Name:     "Set Aside",
		IsFolder: true,
	})
	if err != nil {
		t.Fatalf("doCreateLabel failed: %v", err)
	}
	if folder.Name != "Set Aside" || folder.Type != int(proton.LabelTypeFolder) {
		t.Fatalf("unexpected created folder: %+v", folder)
	}

	labels, err := doGetLabels(handle)
	if err != nil {
		t.Fatalf("doGetLabels failed: %v", err)
	}
	found := false
	for _, l := range labels {
		if l.ID == folder.ID {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("created folder %s missing from GetLabels: %+v", folder.ID, labels)
	}

	// 3. Import a message, list it, decrypt it to RFC 822, toggle read, move label, delete
	rawMsg := "From: Bob <bob@example.com>\r\n" +
		"To: " + loginRes.Session.PrimaryAddress + "\r\n" +
		"Subject: Hello from ProtonNative\r\n" +
		"Message-ID: <hello-123@example.com>\r\n" +
		"MIME-Version: 1.0\r\n" +
		"Content-Type: text/plain; charset=utf-8\r\n\r\n" +
		"Secret body content!\r\n"

	imported, err := doImportMessage(handle, ImportMessageReq{
		LabelIDs:  []string{proton.InboxLabel},
		RFC822B64: base64.StdEncoding.EncodeToString([]byte(rawMsg)),
		Unread:    true,
	})
	if err != nil {
		t.Fatalf("doImportMessage failed: %v", err)
	}
	if imported.MessageID == "" {
		t.Fatalf("expected imported MessageID")
	}

	listed, err := doListMessages(handle, ListMessagesReq{
		LabelID:  proton.InboxLabel,
		PageSize: 20,
		Desc:     true,
	})
	if err != nil {
		t.Fatalf("doListMessages failed: %v", err)
	}
	if len(listed.Messages) != 1 || listed.Messages[0].ID != imported.MessageID {
		t.Fatalf("unexpected listed messages: %+v", listed.Messages)
	}
	if !listed.Messages[0].Unread {
		t.Fatalf("expected imported message to be unread")
	}

	fetched, err := doGetMessageRFC822(handle, GetMessageReq{MessageID: imported.MessageID})
	if err != nil {
		t.Fatalf("doGetMessageRFC822 failed: %v", err)
	}
	decrypted, err := base64.StdEncoding.DecodeString(fetched.RFC822B64)
	if err != nil {
		t.Fatalf("decode rfc822 failed: %v", err)
	}
	if !strings.Contains(string(decrypted), "Secret body content!") {
		t.Fatalf("decrypted RFC 822 missing expected body: %s", string(decrypted))
	}

	if err := doSetRead(handle, SetReadReq{MessageIDs: []string{imported.MessageID}, Read: true}); err != nil {
		t.Fatalf("doSetRead failed: %v", err)
	}

	if err := doLabelMessages(handle, LabelMessagesRequest{
		MessageIDs: []string{imported.MessageID},
		LabelID:    folder.ID,
		Add:        true,
	}); err != nil {
		t.Fatalf("doLabelMessages add failed: %v", err)
	}

	// 4. Send mail to an external address (ClearScheme) and send a reply with ParentID
	sent, err := doSendMessage(handle, SendMessageReq{
		From:     EmailAddrDTO{Name: "Alice", Address: loginRes.Session.PrimaryAddress},
		To:       []EmailAddrDTO{{Name: "External", Address: "external@example.org"}},
		Subject:  "Outbound test",
		HTMLBody: "<p>Hi external!</p>",
		TextBody: "Hi external!",
	})
	if err != nil {
		t.Fatalf("doSendMessage failed: %v", err)
	}
	if sent.MessageID == "" {
		t.Fatalf("expected sent MessageID")
	}

	reply, err := doSendMessage(handle, SendMessageReq{
		From:       EmailAddrDTO{Name: "Alice", Address: loginRes.Session.PrimaryAddress},
		To:         []EmailAddrDTO{{Name: "Bob", Address: "bob@example.com"}},
		Subject:    "Re: Hello from ProtonNative",
		HTMLBody:   "<p>Thanks Bob!</p>",
		TextBody:   "Thanks Bob!",
		ParentID:   imported.MessageID,
		ExternalID: "<reply-123@example.org>",
	})
	if err != nil {
		t.Fatalf("doSendMessage reply failed: %v", err)
	}
	if reply.MessageID == "" {
		t.Fatalf("expected reply MessageID")
	}

	// 5. Resume session from saved tokens + saltedKeyPass
	resumed, err := doResume(ResumeReq{
		UID:           loginRes.Session.UID,
		AccessToken:   loginRes.Session.AccessToken,
		RefreshToken:  loginRes.Session.RefreshToken,
		SaltedKeyPass: loginRes.Session.SaltedKeyPass,
		HostURL:       srv.GetHostURL(),
		InsecureTLS:   true,
	})
	if err != nil {
		t.Fatalf("doResume failed: %v", err)
	}
	defer func() {
		if s := registry.remove(resumed.Handle); s != nil {
			s.close(false)
		}
	}()
	if resumed.Session == nil || resumed.Session.PrimaryAddress != loginRes.Session.PrimaryAddress {
		t.Fatalf("unexpected resumed session: %+v", resumed)
	}

	// 6. Move to trash and delete permanently
	if err := doLabelMessages(resumed.Handle, LabelMessagesRequest{
		MessageIDs: []string{imported.MessageID},
		LabelID:    proton.TrashLabel,
		Add:        true,
	}); err != nil {
		t.Fatalf("label trash failed: %v", err)
	}
	if err := doDeleteMessages(resumed.Handle, DeleteMessagesReq{
		MessageIDs: []string{imported.MessageID},
	}); err != nil {
		t.Fatalf("doDeleteMessages failed: %v", err)
	}
}

func TestClassifyHumanVerificationError(t *testing.T) {
	apiErr := &proton.APIError{
		Status:  422,
		Code:    proton.HumanVerificationRequired,
		Message: "Human verification required",
		Details: proton.ErrDetails(`{"HumanVerificationMethods":["captcha","email"],"HumanVerificationToken":"tok-abc"}`),
	}

	got := classifyError(apiErr)
	if got.Kind != "human_verification" {
		t.Fatalf("expected human_verification, got %q", got.Kind)
	}
	if got.HV == nil || got.HV.Token != "tok-abc" || len(got.HV.Methods) != 2 {
		t.Fatalf("unexpected HV details: %+v", got.HV)
	}
}

package main

/*
#include <stdint.h>
#include <stdlib.h>
*/
import "C"

import (
	"encoding/json"
	"unsafe"
)

func unmarshalReq[T any](raw *C.char) (T, error) {
	var v T
	if raw == nil {
		return v, nil
	}
	err := json.Unmarshal([]byte(C.GoString(raw)), &v)
	return v, err
}

//export proton_login
func proton_login(reqJSON *C.char) *C.char {
	req, err := unmarshalReq[LoginReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doLogin(req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_submit_2fa
func proton_submit_2fa(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[Submit2FAReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doSubmit2FA(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_submit_mailbox_password
func proton_submit_mailbox_password(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[SubmitMailboxPasswordReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doSubmitMailboxPassword(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_resume
func proton_resume(reqJSON *C.char) *C.char {
	req, err := unmarshalReq[ResumeReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doResume(req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_latest_auth
func proton_latest_auth(handle C.uint64_t) *C.char {
	s, err := registry.get(uint64(handle))
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	return C.CString(encodeOK(s.latestTokens()))
}

//export proton_close
func proton_close(handle C.uint64_t, logout C.int) *C.char {
	if s := registry.remove(uint64(handle)); s != nil {
		s.close(logout != 0)
	}
	return C.CString(encodeOK(map[string]bool{"closed": true}))
}

//export proton_get_labels
func proton_get_labels(handle C.uint64_t) *C.char {
	labels, err := doGetLabels(uint64(handle))
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(labels))
}

//export proton_create_label
func proton_create_label(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[CreateLabelRequest](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	created, err := doCreateLabel(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(created))
}

//export proton_list_messages
func proton_list_messages(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[ListMessagesReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doListMessages(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_get_message_rfc822
func proton_get_message_rfc822(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[GetMessageReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doGetMessageRFC822(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_set_read
func proton_set_read(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[SetReadReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	if err := doSetRead(uint64(handle), req); err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(map[string]bool{"updated": true}))
}

//export proton_label_messages
func proton_label_messages(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[LabelMessagesRequest](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	if err := doLabelMessages(uint64(handle), req); err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(map[string]bool{"updated": true}))
}

//export proton_delete_messages
func proton_delete_messages(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[DeleteMessagesReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	if err := doDeleteMessages(uint64(handle), req); err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(map[string]bool{"deleted": true}))
}

//export proton_import_message
func proton_import_message(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[ImportMessageReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doImportMessage(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_send_message
func proton_send_message(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[SendMessageReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doSendMessage(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_poll_events
func proton_poll_events(handle C.uint64_t, reqJSON *C.char) *C.char {
	req, err := unmarshalReq[PollEventsReq](reqJSON)
	if err != nil {
		return C.CString(encodeTypedErr("invalid_input", err.Error()))
	}
	res, err := doPollEvents(uint64(handle), req)
	if err != nil {
		return C.CString(encodeErr(err))
	}
	return C.CString(encodeOK(res))
}

//export proton_cancel_poll
func proton_cancel_poll(handle C.uint64_t) {
	if s, err := registry.get(uint64(handle)); err == nil {
		s.cancelPoll()
	}
}

//export proton_free_string
func proton_free_string(str *C.char) {
	if str != nil {
		C.free(unsafe.Pointer(str))
	}
}

func main() {}

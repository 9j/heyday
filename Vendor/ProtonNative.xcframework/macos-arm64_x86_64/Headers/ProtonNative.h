#ifndef PROTON_NATIVE_H
#define PROTON_NATIVE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

extern char* proton_login(const char* reqJSON);
extern char* proton_submit_2fa(uint64_t handle, const char* reqJSON);
extern char* proton_submit_mailbox_password(uint64_t handle, const char* reqJSON);
extern char* proton_resume(const char* reqJSON);
extern char* proton_latest_auth(uint64_t handle);
extern char* proton_close(uint64_t handle, int logout);

extern char* proton_get_labels(uint64_t handle);
extern char* proton_create_label(uint64_t handle, const char* reqJSON);
extern char* proton_list_messages(uint64_t handle, const char* reqJSON);
extern char* proton_get_message_rfc822(uint64_t handle, const char* reqJSON);
extern char* proton_set_read(uint64_t handle, const char* reqJSON);
extern char* proton_label_messages(uint64_t handle, const char* reqJSON);
extern char* proton_delete_messages(uint64_t handle, const char* reqJSON);
extern char* proton_import_message(uint64_t handle, const char* reqJSON);
extern char* proton_send_message(uint64_t handle, const char* reqJSON);
extern char* proton_poll_events(uint64_t handle, const char* reqJSON);
extern void proton_cancel_poll(uint64_t handle);

extern void proton_free_string(char* str);

#ifdef __cplusplus
}
#endif

#endif /* PROTON_NATIVE_H */

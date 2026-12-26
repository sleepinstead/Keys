// The Rust core as seen from Swift. Strings are UTF-8. Implemented in src/lib.rs.
#ifndef KEYS_CORE_H
#define KEYS_CORE_H
#include <stddef.h>
#include <stdint.h>

/// Called once per request, on a background thread. `body` is JSON, valid (and wiped) only during the call.
typedef void (*keys_reply_fn)(void *ctx, int32_t status, const uint8_t *body, size_t len);
/// Something for the app to do: "open" (the extension asked for Keys) or "open:connect-browser",
/// "restart" (an update went in). Called on a background thread.
typedef void (*keys_event_fn)(const char *event);

/// Binds 127.0.0.1:port and starts the vault server. NULL when it runs, else a message for the
/// "Keys can't start" alert, to be freed with keys_free.
char *keys_start(uint16_t port, const char *app_version, const char *update_url, const char *update_key,
                 const char *bundle_path, keys_event_fn events);
/// Runs an API request ("/entries") in this process, without HTTP. The session token stays in Rust.
void keys_request(const char *method, const char *path, const uint8_t *body, size_t len, keys_reply_fn reply, void *ctx);
/// Small synchronous helpers: generate, entropy, pin_problem, host, totp, subtitle, expiry. JSON in, JSON out; free with keys_free.
char *keys_call(const char *name, const char *json);
/// Wipes the key and stops the server. Installs a downloaded update unless it was skipped.
void keys_stop(void);
/// Wipes and frees a string from this library.
void keys_free(char *s);
#endif

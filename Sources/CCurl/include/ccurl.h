#ifndef CCURL_H
#define CCURL_H
#include <stddef.h>
#include <stdint.h>

typedef struct {
    const char *url;
    const char *user;
    const char *password;
    const char *proxy;      // "socks5h://host:port" or NULL
    int require_tls;        // explicit TLS (AUTH TLS) must succeed
    int allow_untrusted;    // skip certificate verification
    const char *list_command;            // e.g. "MLSD"; NULL for the default
    const char *const *quotes;           // raw commands to run
    int quote_count;
    int no_body;                         // only run quotes
    int download_fd;                     // -1: deliver data to on_data
    int upload_fd;                       // -1: not an upload
    int64_t upload_size;
    void *context;
    void (*on_data)(void *context, const char *bytes, size_t length);
    int (*on_progress)(void *context, int64_t done);   // non-zero aborts
    void (*on_log)(void *context, int outgoing, const char *bytes, size_t length);
} cc_request;

#define CC_ERROR_SIZE 256

void cc_global_init(void);
void *cc_create(void);
void cc_destroy(void *handle);
/// Returns a CURLcode. The handle keeps its connection open between calls.
int cc_perform(void *handle, const cc_request *request, char *error_buffer);
const char *cc_strerror(int code);
/// Directory the server put us in at login, or NULL.
const char *cc_entry_path(void *handle);
int cc_spawn_pty(const char *path, char *const argv[], char *const envp[], int columns, int rows, int *pid);
void cc_resize_pty(int fd, int columns, int rows);
#endif

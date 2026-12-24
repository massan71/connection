#include "ccurl.h"
#include <curl/curl.h>
#include <errno.h>
#include <unistd.h>

void cc_global_init(void) { curl_global_init(CURL_GLOBAL_DEFAULT); }
void *cc_create(void) { return curl_easy_init(); }
void cc_destroy(void *h) { curl_easy_cleanup(h); }
const char *cc_strerror(int code) { return curl_easy_strerror((CURLcode)code); }

const char *cc_entry_path(void *h) {
    char *path = NULL;
    curl_easy_getinfo((CURL *)h, CURLINFO_FTP_ENTRY_PATH, &path);
    return path;
}

static size_t write_cb(char *ptr, size_t size, size_t n, void *ud) {
    const cc_request *r = ud;
    size_t len = size * n, off = 0;
    if (r->download_fd < 0) {
        r->on_data(r->context, ptr, len);
        return len;
    }
    while (off < len) {
        ssize_t w = write(r->download_fd, ptr + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return 0;   // disk full etc.: curl reports a write error
        }
        off += (size_t)w;
    }
    return len;
}

static size_t read_cb(char *ptr, size_t size, size_t n, void *ud) {
    const cc_request *r = ud;
    ssize_t got;
    do { got = read(r->upload_fd, ptr, size * n); } while (got < 0 && errno == EINTR);
    return got < 0 ? CURL_READFUNC_ABORT : (size_t)got;
}

static int progress_cb(void *ud, curl_off_t dt, curl_off_t dn, curl_off_t ut, curl_off_t un) {
    (void)dt; (void)ut;
    const cc_request *r = ud;
    return r->on_progress(r->context, r->upload_fd >= 0 ? un : dn);
}

static int debug_cb(CURL *h, curl_infotype type, char *data, size_t size, void *ud) {
    (void)h;
    const cc_request *r = ud;
    if (type == CURLINFO_HEADER_IN) r->on_log(r->context, 0, data, size);
    else if (type == CURLINFO_HEADER_OUT) r->on_log(r->context, 1, data, size);
    return 0;
}

int cc_perform(void *handle, const cc_request *r, char *err) {
    CURL *h = handle;
    struct curl_slist *quotes = NULL;
    err[0] = 0;

    curl_easy_reset(h);   // clears options, keeps the live connection
    curl_easy_setopt(h, CURLOPT_ERRORBUFFER, err);
    curl_easy_setopt(h, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(h, CURLOPT_PROTOCOLS_STR, "ftp,ftps");
    curl_easy_setopt(h, CURLOPT_URL, r->url);
    curl_easy_setopt(h, CURLOPT_USERNAME, r->user);
    curl_easy_setopt(h, CURLOPT_PASSWORD, r->password);
    curl_easy_setopt(h, CURLOPT_FTP_FILEMETHOD, (long)CURLFTPMETHOD_SINGLECWD);
    curl_easy_setopt(h, CURLOPT_CONNECTTIMEOUT, 20L);
    curl_easy_setopt(h, CURLOPT_SERVER_RESPONSE_TIMEOUT, 60L);
    curl_easy_setopt(h, CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(h, CURLOPT_LOW_SPEED_TIME, 60L);
    curl_easy_setopt(h, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(h, CURLOPT_BUFFERSIZE, 512L * 1024);
    curl_easy_setopt(h, CURLOPT_UPLOAD_BUFFERSIZE, 512L * 1024);
    curl_easy_setopt(h, CURLOPT_PROXY, r->proxy ? r->proxy : "");   // "" also ignores proxy variables in the environment
    if (r->require_tls) curl_easy_setopt(h, CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
    if (r->allow_untrusted) {
        curl_easy_setopt(h, CURLOPT_SSL_VERIFYPEER, 0L);
        curl_easy_setopt(h, CURLOPT_SSL_VERIFYHOST, 0L);
    }

    curl_easy_setopt(h, CURLOPT_WRITEFUNCTION, write_cb);
    curl_easy_setopt(h, CURLOPT_WRITEDATA, r);
    curl_easy_setopt(h, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(h, CURLOPT_XFERINFOFUNCTION, progress_cb);
    curl_easy_setopt(h, CURLOPT_XFERINFODATA, r);
    curl_easy_setopt(h, CURLOPT_VERBOSE, 1L);
    curl_easy_setopt(h, CURLOPT_DEBUGFUNCTION, debug_cb);
    curl_easy_setopt(h, CURLOPT_DEBUGDATA, r);

    if (r->list_command) curl_easy_setopt(h, CURLOPT_CUSTOMREQUEST, r->list_command);
    if (r->no_body) curl_easy_setopt(h, CURLOPT_NOBODY, 1L);
    if (r->upload_fd >= 0) {
        curl_easy_setopt(h, CURLOPT_UPLOAD, 1L);
        curl_easy_setopt(h, CURLOPT_READFUNCTION, read_cb);
        curl_easy_setopt(h, CURLOPT_READDATA, r);
        curl_easy_setopt(h, CURLOPT_INFILESIZE_LARGE, (curl_off_t)r->upload_size);
    }
    for (int i = 0; i < r->quote_count; i++) quotes = curl_slist_append(quotes, r->quotes[i]);
    if (quotes) curl_easy_setopt(h, CURLOPT_QUOTE, quotes);

    CURLcode code = curl_easy_perform(h);

    // Nothing may point at this call's stack once we return.
    curl_easy_setopt(h, CURLOPT_QUOTE, NULL);
    curl_easy_setopt(h, CURLOPT_ERRORBUFFER, NULL);
    curl_easy_setopt(h, CURLOPT_VERBOSE, 0L);
    curl_easy_setopt(h, CURLOPT_DEBUGFUNCTION, NULL);
    curl_easy_setopt(h, CURLOPT_NOPROGRESS, 1L);
    curl_slist_free_all(quotes);
    return (int)code;
}

#include "PacanidoHTTP.h"
#include <curl/curl.h>

static size_t receive_bytes(char *bytes, size_t size, size_t count, void *context) {
    void (^receive)(const void *, size_t) = context;
    receive(bytes, size * count);
    return size * count;
}

static int check_cancelled(void *context, curl_off_t total_in, curl_off_t in,
                           curl_off_t total_out, curl_off_t out) {
    bool (^cancelled)(void) = context;
    return cancelled();
}

static bool append_header(struct curl_slist **headers, const char *header) {
    struct curl_slist *result = curl_slist_append(*headers, header);
    if (!result) return false;
    *headers = result;
    return true;
}

const char *pacanido_http_request(const char *url, const char *method, const char *authorization,
                                  const char *idempotency, const char *if_match, const void *body, size_t length,
                                  long timeout, long *status, void (^receive)(const void *, size_t),
                                  bool (^cancelled)(void)) {
    CURL *curl = curl_easy_init();
    if (!curl) return curl_easy_strerror(CURLE_FAILED_INIT);
    struct curl_slist *headers = NULL;
    CURLcode result = CURLE_OUT_OF_MEMORY;
    if (!append_header(&headers, "Accept: application/json") || !append_header(&headers, authorization) ||
        (idempotency && !append_header(&headers, idempotency)) ||
        (if_match && !append_header(&headers, if_match)) ||
        (body && !append_header(&headers, "Content-Type: application/json"))) goto finish;

#define SET_OPTION(option, value) do { result = curl_easy_setopt(curl, option, value); if (result != CURLE_OK) goto finish; } while (0)
    SET_OPTION(CURLOPT_PROTOCOLS_STR, "http");
    SET_OPTION(CURLOPT_URL, url);
    SET_OPTION(CURLOPT_FOLLOWLOCATION, 0L);
    SET_OPTION(CURLOPT_NOSIGNAL, 1L);
    SET_OPTION(CURLOPT_TIMEOUT, timeout);
    SET_OPTION(CURLOPT_HTTPHEADER, headers);
    if (body) {
        SET_OPTION(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)length);
        SET_OPTION(CURLOPT_POSTFIELDS, body);
    }
    SET_OPTION(CURLOPT_CUSTOMREQUEST, method);
    SET_OPTION(CURLOPT_WRITEFUNCTION, receive_bytes);
    SET_OPTION(CURLOPT_WRITEDATA, (void *)receive);
    SET_OPTION(CURLOPT_NOPROGRESS, 0L);
    SET_OPTION(CURLOPT_XFERINFOFUNCTION, check_cancelled);
    SET_OPTION(CURLOPT_XFERINFODATA, (void *)cancelled);
#undef SET_OPTION
    result = curl_easy_perform(curl);
    if (result == CURLE_OK) result = curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, status);

finish:
    curl_easy_cleanup(curl);
    curl_slist_free_all(headers);
    return result == CURLE_OK ? NULL : curl_easy_strerror(result);
}

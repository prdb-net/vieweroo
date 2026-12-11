#pragma once

#include <stdbool.h>
#include <stddef.h>

/// Runs a single HTTP request synchronously. Returns a static error message on failure.
const char *pacanido_http_request(const char *url, const char *method, const char *authorization,
                                  const char *idempotency, const char *if_match, const void *body, size_t length,
                                  long timeout, long *status, void (^receive)(const void *, size_t),
                                  bool (^cancelled)(void));

/* Logic-free C ABI declarations for the native doc preview socket boundary. */
#ifndef TKY_PREVIEW_H
#define TKY_PREVIEW_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

int64_t tky_doc_listen(const char *host, int64_t port);
int64_t tky_doc_accept(int64_t listener);
const char *tky_doc_request_line(int64_t client);
void tky_doc_send(int64_t client, const char *data, int64_t len);
void tky_doc_close(int64_t fd);

#ifdef __cplusplus
}
#endif

#endif /* TKY_PREVIEW_H */

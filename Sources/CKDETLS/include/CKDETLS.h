// KDE Connect's TLS (KDEConnect.Link) on mbedTLS, the TLS the app already carries for the phone
// remote (Scripts/build-webrtc.sh builds it into .build/webrtc).
#include <stddef.h>
#include <stdint.h>

typedef struct kde_tls kde_tls;

/// TLS on a connected, blocking socket, as the server or the client, with our certificate and
/// key (DER), trusting only `peer` (DER). NULL on failure, with why in `error`.
kde_tls *kde_tls_open(int fd, int server, const uint8_t *cert, size_t cert_length,
                      const uint8_t *key, size_t key_length, const uint8_t *peer, size_t peer_length,
                      char *error, size_t error_length);
/// Up to `length` bytes: how many, 0 once the connection ended.
long kde_tls_read(kde_tls *tls, uint8_t *data, size_t length);
/// All of `data`: 0, or -1 once the connection ended.
int kde_tls_write(kde_tls *tls, const uint8_t *data, size_t length);
/// Says goodbye, frees it and closes the socket.
void kde_tls_close(kde_tls *tls);

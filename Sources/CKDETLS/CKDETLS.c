#include "CKDETLS.h"

#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/error.h>
#include <mbedtls/net_sockets.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509_crt.h>
#include <psa/crypto.h>

struct kde_tls {
    int fd;
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config config;
    mbedtls_x509_crt mine;
    mbedtls_x509_crt peer;
    mbedtls_pk_context key;
    mbedtls_entropy_context entropy;
    mbedtls_ctr_drbg_context random;
    // One context reads and writes from two threads, which mbedTLS doesn't allow at once.
    pthread_mutex_t lock;
};

static int send_all(void *context, const unsigned char *data, size_t length) {
    int fd = *(int *)context;
    ssize_t sent;
    do { sent = write(fd, data, length); } while (sent < 0 && errno == EINTR);
    return sent < 0 ? MBEDTLS_ERR_NET_SEND_FAILED : (int)sent;
}

static int receive(void *context, unsigned char *data, size_t length) {
    int fd = *(int *)context;
    ssize_t got;
    do { got = read(fd, data, length); } while (got < 0 && errno == EINTR);
    return got < 0 ? MBEDTLS_ERR_NET_RECV_FAILED : (int)got;
}

/// Android's own certificate, byte for byte, and no other.
static int pinned(void *context, mbedtls_x509_crt *certificate, int depth, uint32_t *flags) {
    const mbedtls_x509_crt *peer = context;
    if (depth == 0) {
        int same = certificate->raw.len == peer->raw.len
            && memcmp(certificate->raw.p, peer->raw.p, peer->raw.len) == 0;
        *flags = same ? 0 : MBEDTLS_X509_BADCERT_NOT_TRUSTED;
    }
    return 0;
}

static pthread_once_t psa_once = PTHREAD_ONCE_INIT;
static void psa_start(void) { psa_crypto_init(); }

static void fail(char *error, size_t length, const char *step, int code) {
    char reason[128];
    mbedtls_strerror(code, reason, sizeof reason);
    snprintf(error, length, "%s: %s (-0x%04x)", step, reason, (unsigned)-code);
}

static void release(kde_tls *tls) {
    mbedtls_ssl_free(&tls->ssl);
    mbedtls_ssl_config_free(&tls->config);
    mbedtls_x509_crt_free(&tls->mine);
    mbedtls_x509_crt_free(&tls->peer);
    mbedtls_pk_free(&tls->key);
    mbedtls_ctr_drbg_free(&tls->random);
    mbedtls_entropy_free(&tls->entropy);
    pthread_mutex_destroy(&tls->lock);
    close(tls->fd);
    free(tls);
}

kde_tls *kde_tls_open(int fd, int server, const uint8_t *cert, size_t cert_length,
                      const uint8_t *key, size_t key_length, const uint8_t *peer, size_t peer_length,
                      char *error, size_t error_length) {
    // TLS 1.3 works through PSA, started once for the app.
    pthread_once(&psa_once, psa_start);
    kde_tls *tls = calloc(1, sizeof *tls);
    if (!tls) { close(fd); snprintf(error, error_length, "no memory"); return NULL; }
    tls->fd = fd;
    pthread_mutex_init(&tls->lock, NULL);
    mbedtls_ssl_init(&tls->ssl);
    mbedtls_ssl_config_init(&tls->config);
    mbedtls_x509_crt_init(&tls->mine);
    mbedtls_x509_crt_init(&tls->peer);
    mbedtls_pk_init(&tls->key);
    mbedtls_entropy_init(&tls->entropy);
    mbedtls_ctr_drbg_init(&tls->random);

    int code;
    if ((code = mbedtls_ctr_drbg_seed(&tls->random, mbedtls_entropy_func, &tls->entropy, NULL, 0))) {
        fail(error, error_length, "random", code); goto failed;
    }
    if ((code = mbedtls_x509_crt_parse_der(&tls->mine, cert, cert_length))) {
        fail(error, error_length, "our certificate", code); goto failed;
    }
    if ((code = mbedtls_pk_parse_key(&tls->key, key, key_length, NULL, 0, mbedtls_ctr_drbg_random, &tls->random))) {
        fail(error, error_length, "our key", code); goto failed;
    }
    if ((code = mbedtls_x509_crt_parse_der(&tls->peer, peer, peer_length))) {
        fail(error, error_length, "Android's certificate", code); goto failed;
    }
    if ((code = mbedtls_ssl_config_defaults(&tls->config, server ? MBEDTLS_SSL_IS_SERVER : MBEDTLS_SSL_IS_CLIENT,
                                            MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT))) {
        fail(error, error_length, "settings", code); goto failed;
    }
    mbedtls_ssl_conf_rng(&tls->config, mbedtls_ctr_drbg_random, &tls->random);
    // Each side proves itself with its certificate, as KDE Connect asks; Android's, the one
    // KDE Connect keeps, is the only one trusted, as the anchor itself.
    mbedtls_ssl_conf_authmode(&tls->config, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_ca_chain(&tls->config, &tls->peer, NULL);
    mbedtls_ssl_conf_verify(&tls->config, pinned, &tls->peer);
    if ((code = mbedtls_ssl_conf_own_cert(&tls->config, &tls->mine, &tls->key))) {
        fail(error, error_length, "our identity", code); goto failed;
    }
    if ((code = mbedtls_ssl_setup(&tls->ssl, &tls->config))) {
        fail(error, error_length, "setup", code); goto failed;
    }
    // A pinned certificate names no host to check.
    if (!server && (code = mbedtls_ssl_set_hostname(&tls->ssl, NULL))) {
        fail(error, error_length, "host", code); goto failed;
    }
    mbedtls_ssl_set_bio(&tls->ssl, &tls->fd, send_all, receive, NULL);
    while ((code = mbedtls_ssl_handshake(&tls->ssl))) {
        if (code == MBEDTLS_ERR_SSL_WANT_READ || code == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
        fail(error, error_length, "handshake", code); goto failed;
    }
    return tls;

failed:
    release(tls);
    return NULL;
}

long kde_tls_read(kde_tls *tls, uint8_t *data, size_t length) {
    for (;;) {
        // Waits for data without the lock, so writing goes on meanwhile.
        pthread_mutex_lock(&tls->lock);
        int buffered = mbedtls_ssl_check_pending(&tls->ssl);
        pthread_mutex_unlock(&tls->lock);
        if (!buffered) {
            struct pollfd wait = { .fd = tls->fd, .events = POLLIN };
            if (poll(&wait, 1, -1) < 0) {
                if (errno == EINTR) continue;
                return 0;
            }
        }
        pthread_mutex_lock(&tls->lock);
        int got = mbedtls_ssl_read(&tls->ssl, data, length);
        pthread_mutex_unlock(&tls->lock);
        if (got > 0) return got;
        // Records with no data for us, as TLS 1.3's session tickets.
        if (got == MBEDTLS_ERR_SSL_WANT_READ || got == MBEDTLS_ERR_SSL_WANT_WRITE
            || got == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) continue;
        return 0;
    }
}

int kde_tls_write(kde_tls *tls, const uint8_t *data, size_t length) {
    pthread_mutex_lock(&tls->lock);
    size_t done = 0;
    int result = 0;
    while (done < length) {
        int sent = mbedtls_ssl_write(&tls->ssl, data + done, length - done);
        if (sent > 0) { done += (size_t)sent; continue; }
        if (sent == MBEDTLS_ERR_SSL_WANT_READ || sent == MBEDTLS_ERR_SSL_WANT_WRITE) continue;
        result = -1;
        break;
    }
    pthread_mutex_unlock(&tls->lock);
    return result;
}

void kde_tls_close(kde_tls *tls) {
    if (!tls) return;
    pthread_mutex_lock(&tls->lock);
    mbedtls_ssl_close_notify(&tls->ssl);
    pthread_mutex_unlock(&tls->lock);
    release(tls);
}

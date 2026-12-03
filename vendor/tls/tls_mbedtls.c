// Ponte mínima entre o Odin e o mbedTLS 3.x.
//
// Mantém os structs do mbedTLS fora do Odin: a ABI interna muda entre versões
// e os contextos são grandes. O Odin vê apenas um handle opaco.
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/error.h"
#include "mbedtls/net_sockets.h"
#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"
#include "psa/crypto.h"

typedef struct {
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
    mbedtls_x509_crt cacert;
    mbedtls_entropy_context entropy;
    mbedtls_ctr_drbg_context ctr_drbg;
    int fd;
    int initialized;
    char err[512];
} agnt_tls;

static void set_err(agnt_tls *t, const char *prefix, int ret) {
    if (t == NULL) return;
    char detail[256];
    if (ret != 0) {
        mbedtls_strerror(ret, detail, sizeof(detail));
    } else {
        detail[0] = '\0';
    }
    snprintf(t->err, sizeof(t->err), "%s%s%s", prefix,
             detail[0] ? ": " : "", detail);
}

static int bio_send(void *ctx, const unsigned char *buf, size_t len) {
    agnt_tls *t = (agnt_tls *)ctx;
    ssize_t n;
    do {
        n = send(t->fd, buf, len, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return MBEDTLS_ERR_SSL_WANT_WRITE;
        return MBEDTLS_ERR_NET_SEND_FAILED;
    }
    return (int)n;
}

static int bio_recv(void *ctx, unsigned char *buf, size_t len) {
    agnt_tls *t = (agnt_tls *)ctx;
    ssize_t n;
    do {
        n = recv(t->fd, buf, len, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK) return MBEDTLS_ERR_SSL_WANT_READ;
        return MBEDTLS_ERR_NET_RECV_FAILED;
    }
    return (int)n;
}

static void tls_free(agnt_tls *t) {
    if (t == NULL) return;
    if (t->initialized) {
        mbedtls_ssl_free(&t->ssl);
        mbedtls_ssl_config_free(&t->conf);
    }
    mbedtls_x509_crt_free(&t->cacert);
    mbedtls_ctr_drbg_free(&t->ctr_drbg);
    mbedtls_entropy_free(&t->entropy);
    free(t);
}

static void *tls_connect_impl(int fd, const char *host, const char *ca_path,
                              const unsigned char *ca_pem, size_t ca_len,
                              char *err, size_t err_len) {
    if (err != NULL && err_len > 0) err[0] = '\0';
    if (fd < 0 || host == NULL) {
        if (err != NULL && err_len > 0) snprintf(err, err_len, "fd/host inválido");
        return NULL;
    }
    if (ca_path == NULL || ca_path[0] == '\0')
        ca_path = "/etc/ssl/certs/ca-certificates.crt";

    agnt_tls *t = (agnt_tls *)calloc(1, sizeof(*t));
    if (t == NULL) {
        if (err != NULL && err_len > 0) snprintf(err, err_len, "sem memória");
        return NULL;
    }
    t->fd = fd;
    mbedtls_ssl_init(&t->ssl);
    mbedtls_ssl_config_init(&t->conf);
    mbedtls_x509_crt_init(&t->cacert);
    mbedtls_entropy_init(&t->entropy);
    mbedtls_ctr_drbg_init(&t->ctr_drbg);
    t->initialized = 1;

    // mbedTLS 3.x usa PSA para as primitivas de criptografia. É idempotente.
    psa_status_t ps = psa_crypto_init();
    if (ps != PSA_SUCCESS) {
        set_err(t, "psa_crypto_init", (int)ps);
        goto fail;
    }

    static const unsigned char pers[] = "agnt-tls";
    int ret = mbedtls_ctr_drbg_seed(&t->ctr_drbg, mbedtls_entropy_func,
                                    &t->entropy, pers, sizeof(pers) - 1);
    if (ret != 0) {
        set_err(t, "seed do RNG", ret);
        goto fail;
    }

    if (ca_pem != NULL && ca_len > 0) {
        // O parser PEM do mbedTLS espera um terminador NUL mesmo recebendo
        // o comprimento; o bundle embutido não tem esse byte.
        unsigned char *pem = (unsigned char *)malloc(ca_len + 1);
        if (pem == NULL) {
            set_err(t, "sem memória para CA", 0);
            goto fail;
        }
        memcpy(pem, ca_pem, ca_len);
        pem[ca_len] = '\0';
        ret = mbedtls_x509_crt_parse(&t->cacert, pem, ca_len + 1);
        free(pem);
    } else {
        ret = mbedtls_x509_crt_parse_file(&t->cacert, ca_path);
    }
    if (ret < 0) {
        set_err(t, "carregar CA", ret);
        goto fail;
    }

    ret = mbedtls_ssl_config_defaults(&t->conf, MBEDTLS_SSL_IS_CLIENT,
                                      MBEDTLS_SSL_TRANSPORT_STREAM,
                                      MBEDTLS_SSL_PRESET_DEFAULT);
    if (ret != 0) {
        set_err(t, "config TLS", ret);
        goto fail;
    }
    mbedtls_ssl_conf_authmode(&t->conf, MBEDTLS_SSL_VERIFY_REQUIRED);
    mbedtls_ssl_conf_ca_chain(&t->conf, &t->cacert, NULL);
    mbedtls_ssl_conf_rng(&t->conf, mbedtls_ctr_drbg_random, &t->ctr_drbg);

    ret = mbedtls_ssl_setup(&t->ssl, &t->conf);
    if (ret != 0) {
        set_err(t, "setup TLS", ret);
        goto fail;
    }
    ret = mbedtls_ssl_set_hostname(&t->ssl, host);
    if (ret != 0) {
        set_err(t, "hostname", ret);
        goto fail;
    }
    mbedtls_ssl_set_bio(&t->ssl, t, bio_send, bio_recv, NULL);

    // Socket bloqueante: WANT_READ/WANT_WRITE aqui significa timeout do
    // socket. Falhar é melhor que girar para sempre repetindo o recv.
    ret = mbedtls_ssl_handshake(&t->ssl);
    if (ret != 0) {
        set_err(t, "handshake", ret);
        goto fail;
    }

    uint32_t flags = mbedtls_ssl_get_verify_result(&t->ssl);
    if (flags != 0) {
        char info[256];
        info[0] = '\0';
        mbedtls_x509_crt_verify_info(info, sizeof(info), "", flags);
        snprintf(t->err, sizeof(t->err), "certificado inválido: %s", info);
        goto fail;
    }

    if (err != NULL && err_len > 0) err[0] = '\0';
    return t;

fail:
    if (err != NULL && err_len > 0) {
        snprintf(err, err_len, "%s", t->err[0] ? t->err : "erro TLS");
    }
    tls_free(t);
    return NULL;
}

int agnt_tls_read(void *handle, void *buf, size_t len,
                  char *err, size_t err_len) {
    agnt_tls *t = (agnt_tls *)handle;
    if (t == NULL) return -1;
    int ret = mbedtls_ssl_read(&t->ssl, (unsigned char *)buf, len);
    if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE) return -2;
    if (ret == 0) return 0;
    if (ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) return 0;
    if (ret < 0) {
        if (err != NULL && err_len > 0) {
            mbedtls_strerror(ret, err, err_len);
        }
        return -1;
    }
    return ret;
}

int agnt_tls_write(void *handle, const void *buf, size_t len,
                   char *err, size_t err_len) {
    agnt_tls *t = (agnt_tls *)handle;
    if (t == NULL) return -1;
    int ret = mbedtls_ssl_write(&t->ssl, (const unsigned char *)buf, len);
    if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE) return -2;
    if (ret < 0) {
        if (err != NULL && err_len > 0) {
            mbedtls_strerror(ret, err, err_len);
        }
        return -1;
    }
    return ret;
}

void agnt_tls_close(void *handle) {
    agnt_tls *t = (agnt_tls *)handle;
    if (t == NULL) return;
    (void)mbedtls_ssl_close_notify(&t->ssl);
    tls_free(t);
}

// Variantes públicas: CA por arquivo (debug/testes) ou PEM embutido no
// binário (distribuição de arquivo único).
void *agnt_tls_connect(int fd, const char *host, const char *ca_path,
                       char *err, size_t err_len) {
    return tls_connect_impl(fd, host, ca_path, NULL, 0, err, err_len);
}

void *agnt_tls_connect_pem(int fd, const char *host,
                           const unsigned char *ca_pem, size_t ca_len,
                           char *err, size_t err_len) {
    return tls_connect_impl(fd, host, NULL, ca_pem, ca_len, err, err_len);
}

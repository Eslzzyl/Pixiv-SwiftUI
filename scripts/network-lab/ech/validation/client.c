#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct evidence { int ech; int pending_apple; int openssl; int apple; int apple_failed; };

static int debug(CURL *curl, curl_infotype type, char *data, size_t size, void *user) {
    (void)curl;
    struct evidence *e = user;
    if (type != CURLINFO_TEXT) return 0;
    if (size && getenv("ECH_DEBUG")) fwrite(data, 1, size, stderr);
    const char *ech = "ECH: result 'succeeded'";
    const char *pending = "ECH: result 'accepted, pending Apple SecTrust'";
    const char *openssl = "SSL certificate verified via OpenSSL";
    const char *apple = "SSL certificate verified via Apple SecTrust";
    const char *apple_failed = "Apple SecTrust failure";
    if (memmem(data, size, ech, strlen(ech))) e->ech = 1;
    if (memmem(data, size, pending, strlen(pending))) e->pending_apple = 1;
    if (memmem(data, size, openssl, strlen(openssl))) e->openssl = 1;
    if (memmem(data, size, apple, strlen(apple))) e->apple = 1;
    if (memmem(data, size, apple_failed, strlen(apple_failed))) e->apple_failed = 1;
    return 0;
}

static size_t discard(char *data, size_t size, size_t count, void *user) {
    (void)data; (void)user;
    return size * count;
}

#define SET(option, value) do { CURLcode rc = curl_easy_setopt(curl, option, value); \
    if (rc != CURLE_OK) { fprintf(stderr, #option ": %s\n", curl_easy_strerror(rc)); goto fail; } } while (0)

int main(int argc, char **argv) {
    if (argc != 5) return 2;
    int keepalive = !strcmp(argv[1], "keepalive");
    int resumption = !strcmp(argv[1], "resumption");
    int fresh = !strcmp(argv[1], "fresh");
    int positive = keepalive || resumption || fresh;
    int untrusted = !strcmp(argv[1], "untrusted");
    int bad_ech = !strcmp(argv[1], "wrong-ech");
    if (!positive && !untrusted && !bad_ech && strcmp(argv[1], "expired") && strcmp(argv[1], "wrong-host")) return 2;
    if (curl_global_init(CURL_GLOBAL_DEFAULT)) return 1;
    CURL *curl = curl_easy_init();
    if (!curl) return 1;
    struct curl_slist *route = NULL;
    struct evidence e = {0};
    char url[128], mapping[128], error[CURL_ERROR_SIZE] = {0}, *ech = NULL;
    snprintf(url, sizeof(url), "https://inner.test:%s/", argv[2]);
    snprintf(mapping, sizeof(mapping), "inner.test:%s:127.0.0.1", argv[2]);
    route = curl_slist_append(NULL, mapping);
    ech = malloc(strlen(argv[3]) + 5);
    if (!route || !ech) goto fail;
    sprintf(ech, "ecl:%s", argv[3]);
    SET(CURLOPT_URL, url);
    SET(CURLOPT_RESOLVE, route);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    SET(CURLOPT_SSLVERSION, CURL_SSLVERSION_TLSv1_3 | CURL_SSLVERSION_MAX_TLSv1_3);
    if (!untrusted) SET(CURLOPT_CAINFO, argv[4]);
    SET(CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_1);
    if (resumption || fresh) SET(CURLOPT_FORBID_REUSE, 1L);
    if (fresh) SET(CURLOPT_SSL_SESSIONID_CACHE, 0L);
    SET(CURLOPT_TIMEOUT_MS, 5000L);
    SET(CURLOPT_WRITEFUNCTION, discard);
    SET(CURLOPT_ERRORBUFFER, error);
    SET(CURLOPT_DEBUGFUNCTION, debug);
    SET(CURLOPT_DEBUGDATA, &e);
    SET(CURLOPT_VERBOSE, 1L);
    SET(CURLOPT_ECH, "hard");
    SET(CURLOPT_ECH, ech);
    for (int i = 0; i < (positive ? 2 : 1); i++) {
        e = (struct evidence){0};
        error[0] = '\0';
        CURLcode rc = curl_easy_perform(curl);
        long http = 0, connects = -1;
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &http);
        curl_easy_getinfo(curl, CURLINFO_NUM_CONNECTS, &connects);
        printf("%s request=%d curl=%d http=%ld connects=%ld ech=%d pending_apple=%d openssl=%d apple=%d\n", argv[1], i + 1, rc, http, connects, e.ech, e.pending_apple, e.openssl, e.apple);
        if ((positive ? (rc != CURLE_OK || http != 200 || connects != (keepalive && i == 1 ? 0 : 1) ||
                         (!(keepalive && i == 1) && (!e.ech || !e.openssl))) :
             (bad_ech ? rc != CURLE_ECH_REQUIRED : rc != CURLE_PEER_FAILED_VERIFICATION || (untrusted && (!e.pending_apple || !e.apple_failed)))) ||
            (!strcmp(argv[1], "expired") && !strstr(error, "expired")) ||
            (!strcmp(argv[1], "wrong-host") && !strstr(error, "subject") && !strstr(error, "host"))) {
            fprintf(stderr, "unexpected result: %s: %s\n", curl_easy_strerror(rc), error);
            goto fail;
        }
    }
    free(ech); curl_slist_free_all(route); curl_easy_cleanup(curl); curl_global_cleanup();
    return 0;
fail:
    free(ech); curl_slist_free_all(route); curl_easy_cleanup(curl); curl_global_cleanup();
    return 1;
}

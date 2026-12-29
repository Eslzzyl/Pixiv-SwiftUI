#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct evidence { int ech_succeeded; int ech_pending; int ech_bad_name; int openssl_verified; int apple_verified; };

struct ssl_st;
extern int SSL_session_reused(const struct ssl_st *ssl);

struct session {
    CURL *handle;
    int resumed;
};

static size_t observe_session(char *data, size_t size, size_t count, void *user) {
    (void)data;
    struct session *session = user;
    struct curl_tlssessioninfo *info = NULL;
    if (session->resumed < 0 && curl_easy_getinfo(session->handle, CURLINFO_TLS_SSL_PTR, &info) == CURLE_OK &&
        info && info->backend == CURLSSLBACKEND_OPENSSL && info->internals)
        session->resumed = SSL_session_reused(info->internals);
    return size * count;
}

static int contains(const char *data, size_t size, const char *needle) {
    size_t length = strlen(needle);
    for (size_t i = 0; i + length <= size; ++i)
        if (memcmp(data + i, needle, length) == 0) return 1;
    return 0;
}

static int debug_callback(CURL *handle, curl_infotype type, char *data,
                          size_t size, void *user) {
    (void)handle;
    struct evidence *evidence = user;
    if (type == CURLINFO_TEXT && contains(data, size, "ECH: result 'succeeded'"))
        evidence->ech_succeeded = 1;
    if (type == CURLINFO_TEXT && contains(data, size, "ECH: result 'accepted, pending Apple SecTrust'"))
        evidence->ech_pending = 1;
    if (type == CURLINFO_TEXT && contains(data, size, "ECH: result 'bad name (unexpected)'"))
        evidence->ech_bad_name = 1;
    if (type == CURLINFO_TEXT && contains(data, size, "SSL certificate verified via OpenSSL"))
        evidence->openssl_verified = 1;
    if (type == CURLINFO_TEXT && contains(data, size, "SSL certificate verified via Apple SecTrust"))
        evidence->apple_verified = 1;
    if (type == CURLINFO_TEXT && getenv("ECH_DEBUG") &&
        (contains(data, size, "ECH:") || contains(data, size, "SSL_connect") ||
         contains(data, size, "certificate") || contains(data, size, "TLS alert")))
        fwrite(data, 1, size, stderr);
    return 0;
}

static size_t discard(char *data, size_t size, size_t count, void *user) {
    (void)data;
    (void)user;
    return size * count;
}

#define SET(option, value) do { result = curl_easy_setopt(handle, option, value); \
    if (result != CURLE_OK) goto report; } while (0)

int main(int argc, char **argv) {
    if (argc < 3 || argc > 4 ||
        (strcmp(argv[1], "baseline") && strcmp(argv[1], "ech") &&
         strcmp(argv[1], "ech-default-trust") && strcmp(argv[1], "invalid") && strcmp(argv[1], "h3")) ||
        (strcmp(argv[2], "104.18.10.118") && strcmp(argv[2], "104.18.11.118"))) {
        fprintf(stderr, "usage: native_request baseline|ech|ech-default-trust|invalid|h3 IP [base64-config]\n");
        return 2;
    }
    int use_ech = !strcmp(argv[1], "ech") || !strcmp(argv[1], "ech-default-trust") || !strcmp(argv[1], "invalid");
    if ((use_ech && argc != 4) || (!use_ech && argc != 3)) return 2;
    unsetenv("SSLKEYLOGFILE");
    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) return 1;
    CURL *handle = curl_easy_init();
    if (!handle) { curl_global_cleanup(); return 1; }
    struct curl_slist *resolve = NULL;
    char mapping[80];
    const char *port = getenv("ECH_LAB_PORT");
    if (port) {
        if (!*port || strspn(port, "0123456789") != strlen(port) || strlen(port) > 5 ||
            atoi(port) < 1024 || atoi(port) > 65535) return 2;
        snprintf(mapping, sizeof(mapping), "app-api.pixiv.net:443:127.0.0.1:%s", port);
    } else {
        snprintf(mapping, sizeof(mapping), "app-api.pixiv.net:443:%s", argv[2]);
    }
    resolve = curl_slist_append(NULL, mapping);
    if (!resolve) { curl_easy_cleanup(handle); curl_global_cleanup(); return 1; }
    char *ech_arg = NULL;
    if (use_ech) {
        size_t length = strlen(argv[3]);
        ech_arg = malloc(length + 5);
        if (!ech_arg) { curl_slist_free_all(resolve); curl_easy_cleanup(handle); curl_global_cleanup(); return 1; }
        memcpy(ech_arg, "ecl:", 4);
        memcpy(ech_arg + 4, argv[3], length + 1);
    }
    struct evidence evidence = {0}, second = {0};
    CURLcode result = CURLE_OK;
    long status = 0, version = 0, verification = -1;
    struct session session = {handle, -1};
    int check_reuse = !strcmp(argv[1], "ech-default-trust") && getenv("ECH_REUSE");
    int reuse_code[2] = {-1, -1};
    long connects[2] = {-1, -1}, statuses[2] = {0}, verified[2] = {-1, -1};
    curl_off_t connect_us = 0, appconnect_us = 0, total_us = 0;
    char *remote_ip = NULL;
    const curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
    SET(CURLOPT_URL, "https://app-api.pixiv.net/v2/search/autocomplete?word=cat");
    if (port) SET(CURLOPT_CONNECT_TO, resolve);
    else SET(CURLOPT_RESOLVE, resolve);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    if (strcmp(argv[1], "h3") && strcmp(argv[1], "ech-default-trust")) {
        const char *ca_file = getenv("ECH_CA_BUNDLE");
        SET(CURLOPT_CAINFO, ca_file && *ca_file ? ca_file : "/etc/ssl/cert.pem");
    }
    SET(CURLOPT_SSLVERSION, CURL_SSLVERSION_TLSv1_3 | CURL_SSLVERSION_MAX_TLSv1_3);
    SET(CURLOPT_CONNECTTIMEOUT_MS, 6000L);
    SET(CURLOPT_TIMEOUT_MS, 12000L);
    SET(CURLOPT_USERAGENT, "ech-research/1.0");
    SET(CURLOPT_WRITEFUNCTION, discard);
    if (check_reuse) {
        SET(CURLOPT_HEADERFUNCTION, observe_session);
        SET(CURLOPT_HEADERDATA, &session);
    }
    SET(CURLOPT_DEBUGFUNCTION, debug_callback);
    SET(CURLOPT_DEBUGDATA, &evidence);
    SET(CURLOPT_VERBOSE, 1L);
    SET(CURLOPT_HTTP_VERSION, !strcmp(argv[1], "h3") ? CURL_HTTP_VERSION_3ONLY : CURL_HTTP_VERSION_1_1);
    if (use_ech) {
        SET(CURLOPT_ECH, "hard");
        SET(CURLOPT_ECH, ech_arg);
    }
    result = curl_easy_perform(handle);
report:
    curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(handle, CURLINFO_HTTP_VERSION, &version);
    curl_easy_getinfo(handle, CURLINFO_SSL_VERIFYRESULT, &verification);
    curl_easy_getinfo(handle, CURLINFO_CONNECT_TIME_T, &connect_us);
    curl_easy_getinfo(handle, CURLINFO_APPCONNECT_TIME_T, &appconnect_us);
    curl_easy_getinfo(handle, CURLINFO_PRIMARY_IP, &remote_ip);
    curl_easy_getinfo(handle, CURLINFO_TOTAL_TIME_T, &total_us);
    int remote_matches = remote_ip && !strcmp(remote_ip, port ? "127.0.0.1" : argv[2]);
    if (check_reuse && result == CURLE_OK) {
        for (int i = 0; i < 2; i++) {
            session.resumed = -1;
            if (curl_easy_setopt(handle, CURLOPT_DEBUGDATA, &second) != CURLE_OK ||
                curl_easy_setopt(handle, CURLOPT_FRESH_CONNECT, (long)i) != CURLE_OK) return 2;
            reuse_code[i] = curl_easy_perform(handle);
            curl_easy_getinfo(handle, CURLINFO_NUM_CONNECTS, &connects[i]);
            curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &statuses[i]);
            curl_easy_getinfo(handle, CURLINFO_SSL_VERIFYRESULT, &verified[i]);
        }
    }
    printf("{\"mode\":\"%s\",\"ip\":\"%s\",\"curl\":\"%s\",\"tls\":\"%s\","
           "\"curl_code\":%d,\"http_status\":%ld,\"http_version\":%ld,"
           "\"verify_result\":%ld,\"transfer_and_verify_ok\":%s,\"ech_status_succeeded\":%s,"
           "\"ech_deferred_to_sectrust\":%s,\"ech_status_bad_name\":%s,\"openssl_verified\":%s,\"apple_verified\":%s,\"remote_ip_matches\":%s,"
           "\"connect_us\":%lld,\"appconnect_us\":%lld,\"total_us\":%lld",
           argv[1], argv[2], info->version, info->ssl_version, (int)result, status, version,
           verification, result == CURLE_OK && verification == 0 ? "true" : "false",
           evidence.ech_succeeded || (evidence.ech_pending && evidence.apple_verified && result == CURLE_OK && verification == 0) ? "true" : "false",
           evidence.ech_pending ? "true" : "false", evidence.ech_bad_name ? "true" : "false",
           evidence.openssl_verified ? "true" : "false", evidence.apple_verified ? "true" : "false",
           remote_matches ? "true" : "false", (long long)connect_us, (long long)appconnect_us, (long long)total_us);
    if (check_reuse) {
        for (int i = 0; i < 2; i++)
            printf(",\"%s\":{\"curl_code\":%d,\"http_status\":%ld,\"new_connections\":%ld,\"verify_result\":%ld}",
                   i ? "fresh" : "reuse", reuse_code[i], statuses[i], connects[i], verified[i]);
        printf(",\"fresh_session_resumed\":%d", session.resumed);
    }
    puts("}");
    free(ech_arg);
    curl_slist_free_all(resolve);
    curl_easy_cleanup(handle);
    curl_global_cleanup();
    return 0;
}

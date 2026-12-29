#include <curl/curl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct response {
    FILE *body;
    size_t bytes;
    int ready;
};

static size_t write_body(char *data, size_t size, size_t count, void *context) {
    struct response *response = context;
    size_t bytes = size * count;
    if (size && bytes / size != count) return 0;
    if (bytes > 262144 - response->bytes) return 0;
    size_t written = fwrite(data, 1, bytes, response->body);
    response->bytes += written;
    return written;
}

static int ready(void *context, char *remote_ip, char *local_ip, int remote_port, int local_port) {
    (void)remote_ip; (void)local_ip; (void)remote_port; (void)local_port;
    ((struct response *)context)->ready = 1;
    return CURL_PREREQFUNC_OK;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--version") == 0) {
        puts(curl_version());
        return 0;
    }
    if (argc != 6) return 2;
    const char *host = argv[1], *ip = argv[2], *url = argv[3], *accept = argv[4];
    FILE *body = fopen(argv[5], "wb");
    if (!body) return 2;
    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK) return 2;
    CURL *curl = curl_easy_init();
    if (!curl) return 2;
    struct response response = { .body = body };
    char resolve[256], header[128];
    snprintf(resolve, sizeof(resolve), "%s:443:%s", host, ip);
    snprintf(header, sizeof(header), "Accept: %s", accept);
    struct curl_slist *addresses = curl_slist_append(NULL, resolve);
    struct curl_slist *headers = curl_slist_append(NULL, header);
    if (!addresses || !headers) return 2;
    if (strcmp(host, "app-api.pixiv.net") == 0) {
        struct curl_slist *next = curl_slist_append(headers, "App-OS: ios");
        if (!next) return 2;
        headers = next;
        next = curl_slist_append(headers, "App-OS-Version: 14.6");
        if (!next) return 2;
        headers = next;
    }
#define SET(option, value) do { if (curl_easy_setopt(curl, option, value) != CURLE_OK) return 2; } while (0)
    SET(CURLOPT_URL, url);
    SET(CURLOPT_USERAGENT, "PixivIOSApp/7.13.3 (iOS 14.6; iPhone13,2)");
    SET(CURLOPT_RESOLVE, addresses);
    SET(CURLOPT_HTTPHEADER, headers);
    SET(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_3ONLY);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_CONNECTTIMEOUT_MS, 3000L);
    SET(CURLOPT_TIMEOUT_MS, 5000L);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_SSL_VERIFYPEER, 1L);
    SET(CURLOPT_SSL_VERIFYHOST, 2L);
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_WRITEFUNCTION, write_body);
    SET(CURLOPT_WRITEDATA, &response);
    SET(CURLOPT_PREREQFUNCTION, ready);
    SET(CURLOPT_PREREQDATA, &response);
    CURLcode result = curl_easy_perform(curl);
    long status = 0, version = 0, verify = 0;
    curl_off_t connect = 0, handshake = 0, first_byte = 0, total = 0;
    char *actual_ip = NULL, *content_type = NULL;
    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
    curl_easy_getinfo(curl, CURLINFO_HTTP_VERSION, &version);
    curl_easy_getinfo(curl, CURLINFO_SSL_VERIFYRESULT, &verify);
    curl_easy_getinfo(curl, CURLINFO_PRIMARY_IP, &actual_ip);
    curl_easy_getinfo(curl, CURLINFO_CONTENT_TYPE, &content_type);
    curl_easy_getinfo(curl, CURLINFO_CONNECT_TIME_T, &connect);
    curl_easy_getinfo(curl, CURLINFO_APPCONNECT_TIME_T, &handshake);
    curl_easy_getinfo(curl, CURLINFO_STARTTRANSFER_TIME_T, &first_byte);
    curl_easy_getinfo(curl, CURLINFO_TOTAL_TIME_T, &total);
    fclose(body);
    printf("%d\t%ld\t%ld\t%ld\t%d\t%s\t%s\t%lld\t%lld\t%lld\t%lld\t%zu\n",
           (int)result, status, version, verify, response.ready,
           actual_ip ? actual_ip : "", content_type ? content_type : "",
           (long long)connect, (long long)handshake, (long long)first_byte,
           (long long)total, response.bytes);
    curl_slist_free_all(addresses);
    curl_slist_free_all(headers);
    curl_easy_cleanup(curl);
    curl_global_cleanup();
    return 0;
}

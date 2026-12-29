#include <curl/curl.h>
#include <stdio.h>

int main(void) {
    CURLcode init = curl_global_init(CURL_GLOBAL_DEFAULT);
    if (init != CURLE_OK) {
        fprintf(stderr, "curl_global_init: %s\n", curl_easy_strerror(init));
        return 1;
    }
    const curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
    printf("curl=%s\ntls=%s\nfeatures=", info->version, info->ssl_version);
    if (info->feature_names) {
        for (const char *const *p = info->feature_names; *p; ++p)
            printf("%s%s", p == info->feature_names ? "" : ",", *p);
    }
    putchar('\n');
    CURL *handle = curl_easy_init();
    if (!handle) {
        curl_global_cleanup();
        return 1;
    }
    CURLcode result = curl_easy_setopt(handle, CURLOPT_ECH, "hard");
    printf("CURLOPT_ECH hard=%d (%s)\n", (int)result, curl_easy_strerror(result));
    result = curl_easy_setopt(handle, CURLOPT_ECH, "ecl:AAL+DQ==");
    printf("CURLOPT_ECH ecl=%d (%s)\n", (int)result, curl_easy_strerror(result));
    curl_easy_cleanup(handle);
    curl_global_cleanup();
    return 0;
}

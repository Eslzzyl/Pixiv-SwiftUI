#ifndef NATIVE_CURL_H
#define NATIVE_CURL_H

#include <curl/curl.h>

#ifdef __cplusplus
extern "C" {
#endif

CURLMcode native_curl_multi_setopt_long(CURLM *multi, CURLMoption option, long value);
CURLcode native_curl_setopt_long(CURL *curl, CURLoption option, long value);
CURLcode native_curl_setopt_string(CURL *curl, CURLoption option, const char *value);
CURLcode native_curl_setopt_pointer(CURL *curl, CURLoption option, void *value);
CURLcode native_curl_setopt_off_t(CURL *curl, CURLoption option, curl_off_t value);
CURLcode native_curl_setopt_write_callback(CURL *curl, CURLoption option, curl_write_callback value);
CURLcode native_curl_setopt_read_callback(CURL *curl, CURLoption option, curl_read_callback value);
CURLcode native_curl_setopt_progress_callback(CURL *curl, CURLoption option, curl_xferinfo_callback value);
CURLcode native_curl_setopt_prereq_callback(CURL *curl, CURLoption option, curl_prereq_callback value);
CURLcode native_curl_getinfo_long(CURL *curl, CURLINFO info, long *value);
CURLcode native_curl_getinfo_off_t(CURL *curl, CURLINFO info, curl_off_t *value);
CURLcode native_curl_getinfo_double(CURL *curl, CURLINFO info, double *value);
CURLcode native_curl_getinfo_string(CURL *curl, CURLINFO info, char **value);

#ifdef __cplusplus
}
#endif
#endif

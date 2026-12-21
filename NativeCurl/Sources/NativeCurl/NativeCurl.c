#include "NativeCurl.h"

CURLMcode native_curl_multi_setopt_long(CURLM *m, CURLMoption o, long v) { return curl_multi_setopt(m, o, v); }
CURLcode native_curl_setopt_long(CURL *c, CURLoption o, long v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_string(CURL *c, CURLoption o, const char *v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_pointer(CURL *c, CURLoption o, void *v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_off_t(CURL *c, CURLoption o, curl_off_t v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_write_callback(CURL *c, CURLoption o, curl_write_callback v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_read_callback(CURL *c, CURLoption o, curl_read_callback v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_progress_callback(CURL *c, CURLoption o, curl_xferinfo_callback v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_setopt_prereq_callback(CURL *c, CURLoption o, curl_prereq_callback v) { return curl_easy_setopt(c, o, v); }
CURLcode native_curl_getinfo_long(CURL *c, CURLINFO i, long *v) { return curl_easy_getinfo(c, i, v); }
CURLcode native_curl_getinfo_off_t(CURL *c, CURLINFO i, curl_off_t *v) { return curl_easy_getinfo(c, i, v); }
CURLcode native_curl_getinfo_double(CURL *c, CURLINFO i, double *v) { return curl_easy_getinfo(c, i, v); }
CURLcode native_curl_getinfo_string(CURL *c, CURLINFO i, char **v) { return curl_easy_getinfo(c, i, v); }

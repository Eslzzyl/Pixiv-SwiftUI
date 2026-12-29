#include <curl/curl.h>
#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <ImageIO/ImageIO.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>

#define COUNT 4
#define ART "https://i.pximg.net/c/260x260_80/img-master/img/2025/06/19/17/30/01/131734918_p0_square1200.jpg"
#define CHECK(expr) do { if ((expr) != 0) { fprintf(stderr, "failed: %s\n", #expr); exit(2); } } while (0)

static const char *urls[COUNT] = {"https://app-api.pixiv.net/v1/illust/recommended", ART, ART, ART};

typedef struct {
    CURL *easy;
    CURLM *pool;
    struct curl_slist *route;
    CFMutableDataRef body;
    double done;
    long status, version, connections;
    int decoded;
} Request;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static size_t receive(char *p, size_t size, size_t count, void *arg) {
    Request *r = arg;
    size_t available = 2 * 1024 * 1024 - (size_t)CFDataGetLength(r->body);
    if (size && count > available / size) return 0;
    CFDataAppendBytes(r->body, (const UInt8 *)p, size * count);
    return size * count;
}

static void start_request(Request *r, int i, const char *ip) {
    r->body = CFDataCreateMutable(NULL, 0);
    r->easy = curl_easy_init();
    if (!r->body || !r->easy) exit(2);
    CHECK(curl_easy_setopt(r->easy, CURLOPT_URL, urls[i]));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_3ONLY));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_PROXY, ""));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_CONNECTTIMEOUT_MS, 4000L));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_TIMEOUT_MS, 6000L));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_WRITEFUNCTION, receive));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_WRITEDATA, r));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_PRIVATE, r));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_REFERER, "https://www.pixiv.net/"));
    CHECK(curl_easy_setopt(r->easy, CURLOPT_PIPEWAIT, 1L));
    if (i == 3) CHECK(curl_easy_setopt(r->easy, CURLOPT_RANGE, "0-1023"));
    if (strcmp(ip, "dns")) {
        char entry[128];
        snprintf(entry, sizeof(entry), "::%s:", ip);
        r->route = curl_slist_append(NULL, entry);
        if (!r->route) exit(2);
        CHECK(curl_easy_setopt(r->easy, CURLOPT_CONNECT_TO, r->route));
    }
    CHECK(curl_multi_add_handle(r->pool, r->easy));
}

static void finish(Request *r, int i, CURLcode result, double start) {
    r->done = now() - start;
    CHECK(curl_easy_getinfo(r->easy, CURLINFO_RESPONSE_CODE, &r->status));
    CHECK(curl_easy_getinfo(r->easy, CURLINFO_HTTP_VERSION, &r->version));
    CHECK(curl_easy_getinfo(r->easy, CURLINFO_NUM_CONNECTS, &r->connections));
    CHECK(curl_multi_remove_handle(r->pool, r->easy));
    size_t n = (size_t)CFDataGetLength(r->body);
    printf("request=%d status=%ld curl=%d version=%ld bytes=%zu connections=%ld elapsed=%.3f",
           i, r->status, result, r->version, n, r->connections, r->done);
    if ((i == 1 || i == 2) && result == CURLE_OK && r->status == 200 && n) {
        unsigned char hash[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(CFDataGetBytePtr(r->body), (CC_LONG)n, hash);
        printf(" sha256=");
        for (size_t j = 0; j < sizeof(hash); j++) printf("%02x", hash[j]);
        CGImageSourceRef src = CGImageSourceCreateWithData(r->body, NULL);
        CGImageRef image = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        r->decoded = image != NULL;
        printf(" decoded=%s", image ? "yes" : "no");
        if (image) {
            printf(" dimensions=%zux%zu", CGImageGetWidth(image), CGImageGetHeight(image));
            CGImageRelease(image);
        }
        if (src) CFRelease(src);
    }
    printf("\n");
}

int main(int argc, char **argv) {
    if (argc != 3 || (strcmp(argv[1], "shared") && strcmp(argv[1], "separate"))) {
        fprintf(stderr, "usage: native shared|separate dns|IP\n");
        return 2;
    }
    CHECK(curl_global_init(CURL_GLOBAL_DEFAULT));
    int pools = strcmp(argv[1], "shared") ? 2 : 1;
    Request r[COUNT] = {0};
    CURLM *pool[2];
    for (int k = 0; k < pools; k++) {
        pool[k] = curl_multi_init();
        if (!pool[k]) return 2;
        CHECK(curl_multi_setopt(pool[k], CURLMOPT_MAX_TOTAL_CONNECTIONS, 24L));
        CHECK(curl_multi_setopt(pool[k], CURLMOPT_MAX_HOST_CONNECTIONS, getenv("LAB_LIMIT_ONE") ? 1L : 6L));
        CHECK(curl_multi_setopt(pool[k], CURLMOPT_MAX_CONCURRENT_STREAMS, 6L));
        CHECK(curl_multi_setopt(pool[k], CURLMOPT_MAXCONNECTS, 16L));
    }
    double start = now();
    for (int i = 0; i < COUNT; i++) {
        r[i].pool = pool[i ? pools - 1 : 0];
        start_request(&r[i], i, argv[2]);
    }
    int left = COUNT;
    while (left) {
        if (getenv("LAB_CANCEL") && !r[1].done && now() - start >= 0.1) {
            double cancelled = now();
            finish(&r[1], 1, CURLE_ABORTED_BY_CALLBACK, start);
            printf("cancel_remove_ms=%.3f\n", (now() - cancelled) * 1000);
            left--;
        }
        for (int k = 0; k < pools; k++) {
            int running, n;
            CHECK(curl_multi_perform(pool[k], &running));
            CURLMsg *msg;
            while ((msg = curl_multi_info_read(pool[k], &n))) {
                if (msg->msg != CURLMSG_DONE) continue;
                Request *p = NULL;
                CHECK(curl_easy_getinfo(msg->easy_handle, CURLINFO_PRIVATE, &p));
                finish(p, (int)(p - r), msg->data.result, start);
                left--;
            }
        }
        if (left) {
            struct timespec pause = {0, 10000000};
            nanosleep(&pause, NULL);
        }
    }
    double first = r[0].done, first_image = -1, last = 0;
    long connections = 0;
    for (int i = 0; i < COUNT; i++) {
        if (r[i].done < first) first = r[i].done;
        if (r[i].done > last) last = r[i].done;
        if (r[i].decoded && (first_image < 0 || r[i].done < first_image)) first_image = r[i].done;
        connections += r[i].connections;
    }
    Request *full = r[1].decoded ? &r[1] : &r[2];
    int match = full->decoded && r[3].status == 206 && CFDataGetLength(r[3].body) == 1024 &&
                CFDataGetLength(full->body) >= 1024 &&
                !memcmp(CFDataGetBytePtr(full->body), CFDataGetBytePtr(r[3].body), 1024);
    struct rusage usage;
    getrusage(RUSAGE_SELF, &usage);
    printf("peak_rss_bytes=%ld\n", usage.ru_maxrss);
    double cpu = usage.ru_utime.tv_sec + usage.ru_utime.tv_usec / 1e6 + usage.ru_stime.tv_sec + usage.ru_stime.tv_usec / 1e6;
    printf("summary mode=%s destination=%s first=%.3f first_image=%.3f all=%.3f cpu=%.3f connections=%ld range_matches=%s\n",
           argv[1], argv[2], first, first_image, last, cpu, connections, match ? "yes" : "no");
    for (int i = 0; i < COUNT; i++) {
        curl_easy_cleanup(r[i].easy);
        curl_slist_free_all(r[i].route);
        CFRelease(r[i].body);
    }
    for (int i = 0; i < pools; i++) curl_multi_cleanup(pool[i]);
    curl_global_cleanup();
    return 0;
}

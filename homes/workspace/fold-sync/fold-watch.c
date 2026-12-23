// Ultra-low-memory (~0.9 MB PSS) native Android watcher daemon for fold-sync v3-nano.
//
// Hardened architecture (C1/H4/H5/M3/M4/M6/M8):
//   - Subscribes to Android IClipboard via libbinder_ndk.so (+ DeathRecipient on system_server).
//   - Watches /sdcard/DCIM/Screenshots via kernel inotify (zero Java startup for screenshots).
//   - Tailscale-only TCP (getsockname verified in 100.64.0.0/10), domain-separated mutual
//     HMAC-SHA256 auth ("c2s"/"s2c"), battery-friendly 5m Fold-only PING + TCP_USER_TIMEOUT.
//   - Authenticated A/B OTA self-update (watch, bridge, scrcpy) with per-frame HMAC, fsync,
//     .prev rollback backup, and Mac MSG_OTA_COMMIT cleanup.
//   - --daemon READY pipe: parent prints STARTED only after binder + inotify + health bind succeed.
//   - Authenticated loopback health probe on 127.0.0.1:49877 (HMAC(token, "hlth" || nonce)).
//   - Scale-to-Zero FoldClipBridge Java worker (-Xms2m -Xmx64m, 30s idle auto-exit).

#define _GNU_SOURCE
#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>
#include <arpa/inet.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/system_properties.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_TEXT_BYTES      (1u * 1024u * 1024u)
#define MAX_IMAGE_BYTES     (15u * 1024u * 1024u)
#define MAX_FRAME_BYTES     (MAX_IMAGE_BYTES + 256u)
#define MAX_OTA_BYTES       (4u * 1024u * 1024u)
#define HEARTBEAT_SEC       300
#define READ_TIMEOUT_SEC    720
#define TCP_USER_TIMEOUT_MS 15000
#define WORKER_IDLE_SEC     30
#define HEALTH_PORT         49877

enum {
    MSG_AUTH_CHALLENGE = 0x01,
    MSG_AUTH_RESPONSE  = 0x02,
    MSG_AUTH_OK        = 0x03,
    MSG_PING           = 0x04,
    MSG_PONG           = 0x05,
    MSG_OTA_BRIDGE     = 0x07, // [hmac:32B][idLen:1B][id][bytes]
    MSG_OTA_WATCH      = 0x08, // [hmac:32B][idLen:1B][id][bytes]
    MSG_OTA_ACK        = 0x09,
    MSG_OTA_COMMIT     = 0x0a, // Mac -> Fold: safe to remove .prev backup
    MSG_OTA_SCRCPY     = 0x0b, // [hmac:32B][idLen:1B][id][bytes]
    MSG_FOLD_TEXT      = 0x10,
    MSG_FOLD_IMG       = 0x11, // [src:1B (0=clip,1=shot)][raw image bytes]
    MSG_MAC_TEXT       = 0x20,
    MSG_MAC_IMG        = 0x21, // [mimeLen:1B][mime][raw image bytes]
    MSG_SET_ACK        = 0x22, // Fold -> Mac: end-to-end clipboard write succeeded
    MSG_ERR            = 0x30,
    // Internal watcher <-> Java worker pipe messages
    WMSG_READ_CLIP     = 0x40,
    WMSG_SET_TEXT      = 0x41,
    WMSG_SET_IMG       = 0x42,
    WMSG_NOOP          = 0x43,
};

// ---- Minimal self-contained SHA-256 & HMAC-SHA256 ----

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} sha256_ctx;

static const uint32_t K256[64] = {
    0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
    0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
    0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
    0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
    0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
    0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
    0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
    0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2
};

static inline uint32_t rotr32(uint32_t x, uint32_t n) { return (x >> n) | (x << (32 - n)); }

static void sha256_transform(sha256_ctx *c, const uint8_t blk[64]) {
    uint32_t m[64];
    for (int i = 0; i < 16; i++) {
        m[i] = ((uint32_t)blk[i * 4] << 24) | ((uint32_t)blk[i * 4 + 1] << 16) |
               ((uint32_t)blk[i * 4 + 2] << 8) | ((uint32_t)blk[i * 4 + 3]);
    }
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = rotr32(m[i - 15], 7) ^ rotr32(m[i - 15], 18) ^ (m[i - 15] >> 3);
        uint32_t s1 = rotr32(m[i - 2], 17) ^ rotr32(m[i - 2], 19) ^ (m[i - 2] >> 10);
        m[i] = m[i - 16] + s0 + m[i - 7] + s1;
    }
    uint32_t a = c->state[0], b = c->state[1], cc = c->state[2], d = c->state[3];
    uint32_t e = c->state[4], f = c->state[5], g = c->state[6], h = c->state[7];
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = h + (rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)) + ((e & f) ^ ((~e) & g)) + K256[i] + m[i];
        uint32_t t2 = (rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)) + ((a & b) ^ (a & cc) ^ (b & cc));
        h = g; g = f; f = e; e = d + t1;
        d = cc; cc = b; b = a; a = t1 + t2;
    }
    c->state[0] += a; c->state[1] += b; c->state[2] += cc; c->state[3] += d;
    c->state[4] += e; c->state[5] += f; c->state[6] += g; c->state[7] += h;
}

static void sha256_init(sha256_ctx *c) {
    c->datalen = 0; c->bitlen = 0;
    c->state[0] = 0x6a09e667; c->state[1] = 0xbb67ae85; c->state[2] = 0x3c6ef372; c->state[3] = 0xa54ff53a;
    c->state[4] = 0x510e527f; c->state[5] = 0x9b05688c; c->state[6] = 0x1f83d9ab; c->state[7] = 0x5be0cd19;
}

static void sha256_update(sha256_ctx *c, const uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        c->data[c->datalen++] = data[i];
        if (c->datalen == 64) {
            sha256_transform(c, c->data);
            c->bitlen += 512;
            c->datalen = 0;
        }
    }
}

static void sha256_final(sha256_ctx *c, uint8_t hash[32]) {
    size_t i = c->datalen;
    c->data[i++] = 0x80;
    if (i > 56) {
        while (i < 64) c->data[i++] = 0;
        sha256_transform(c, c->data);
        i = 0;
    }
    while (i < 56) c->data[i++] = 0;
    c->bitlen += c->datalen * 8;
    for (int j = 7; j >= 0; j--) c->data[56 + (7 - j)] = (uint8_t)(c->bitlen >> (j * 8));
    sha256_transform(c, c->data);
    for (int j = 0; j < 8; j++) {
        hash[j * 4]     = (uint8_t)(c->state[j] >> 24);
        hash[j * 4 + 1] = (uint8_t)(c->state[j] >> 16);
        hash[j * 4 + 2] = (uint8_t)(c->state[j] >> 8);
        hash[j * 4 + 3] = (uint8_t)(c->state[j]);
    }
}

static void hmac_sha256_parts(const uint8_t *key, size_t klen,
                              const uint8_t *p1, size_t l1,
                              const uint8_t *p2, size_t l2,
                              uint8_t out[32]) {
    uint8_t kblk[64], ipad[64], opad[64], inner[32];
    memset(kblk, 0, sizeof(kblk));
    if (klen > 64) {
        sha256_ctx kc; sha256_init(&kc); sha256_update(&kc, key, klen); sha256_final(&kc, kblk);
    } else {
        memcpy(kblk, key, klen);
    }
    for (int i = 0; i < 64; i++) { ipad[i] = kblk[i] ^ 0x36; opad[i] = kblk[i] ^ 0x5c; }
    sha256_ctx ic; sha256_init(&ic); sha256_update(&ic, ipad, 64);
    if (p1 && l1 > 0) sha256_update(&ic, p1, l1);
    if (p2 && l2 > 0) sha256_update(&ic, p2, l2);
    sha256_final(&ic, inner);
    sha256_ctx oc; sha256_init(&oc); sha256_update(&oc, opad, 64); sha256_update(&oc, inner, 32);
    sha256_final(&oc, out);
    memset(kblk, 0, sizeof(kblk)); memset(ipad, 0, sizeof(ipad));
    memset(opad, 0, sizeof(opad)); memset(inner, 0, sizeof(inner));
}

static bool ct_equal32(const uint8_t a[32], const uint8_t b[32]) {
    uint8_t d = 0;
    for (int i = 0; i < 32; i++) d |= (uint8_t)(a[i] ^ b[i]);
    return d == 0;
}

static int hex_decode(const char *hex, uint8_t *out, size_t max_out) {
    size_t n = 0;
    while (*hex && n < max_out) {
        while (*hex == ' ' || *hex == '\n' || *hex == '\r' || *hex == '\t') hex++;
        if (!hex[0] || !hex[1]) break;
        unsigned int v = 0;
        if (sscanf(hex, "%2x", &v) != 1) return -1;
        out[n++] = (uint8_t)v;
        hex += 2;
    }
    return (int)n;
}

static void hex_encode32(const uint8_t in[32], char out[65]) {
    static const char kHex[] = "0123456789abcdef";
    for (int i = 0; i < 32; i++) {
        out[i * 2]     = kHex[(in[i] >> 4) & 0xf];
        out[i * 2 + 1] = kHex[in[i] & 0xf];
    }
    out[64] = '\0';
}

// ---- Native Binder NDK listener + DeathRecipient ----

typedef AIBinder *(*fn_checkService)(const char *);
typedef void (*fn_startThreadPool)(void);
typedef AIBinder_DeathRecipient *(*fn_DeathRecipient_new)(AIBinder_DeathRecipient_onBinderDied);
typedef binder_status_t (*fn_linkToDeath)(AIBinder *, AIBinder_DeathRecipient *, void *);

static int g_clip_pipe[2] = { -1, -1 };
static volatile sig_atomic_t g_stop = 0;

static void on_signal(int sig) {
    (void)sig;
    g_stop = 1;
}

static void on_clipboard_service_died(void *cookie) {
    (void)cookie;
    g_stop = 1;
    uint8_t b = 1;
    if (g_clip_pipe[1] >= 0) {
        ssize_t r = write(g_clip_pipe[1], &b, 1);
        (void)r;
    }
}

static void *binder_onCreate(void *args) { return args; }
static void binder_onDestroy(void *userData) { (void)userData; }
static binder_status_t binder_dummy(AIBinder *b, transaction_code_t c, const AParcel *i, AParcel *o) {
    (void)b; (void)c; (void)i; (void)o;
    return STATUS_OK;
}

static binder_status_t binder_onClipChanged(AIBinder *b, transaction_code_t code,
                                            const AParcel *in, AParcel *out) {
    (void)b; (void)in; (void)out;
    if (code == 1 && g_clip_pipe[1] >= 0) {
        uint8_t byte = 1;
        ssize_t r = write(g_clip_pipe[1], &byte, 1);
        (void)r;
    }
    return STATUS_OK;
}

// ---- Framed I/O helpers ----

static int64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000LL + ts.tv_nsec / 1000000LL;
}

static bool write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, p + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        sent += (size_t)n;
    }
    return true;
}

static bool read_all_timeout(int fd, void *buf, size_t len, int timeout_ms) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    int64_t deadline = mono_ms() + timeout_ms;
    while (got < len) {
        if (g_stop) return false;
        int64_t rem = deadline - mono_ms();
        if (rem <= 0) return false;
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        int pr = poll(&pfd, 1, (int)(rem > 5000 ? 5000 : rem));
        if (pr < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (pr == 0) continue;
        ssize_t n = read(fd, p + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        got += (size_t)n;
    }
    return true;
}

static bool send_frame(int fd, uint8_t type, const void *payload, uint32_t len) {
    uint8_t hdr[5];
    hdr[0] = type;
    hdr[1] = (uint8_t)(len >> 24);
    hdr[2] = (uint8_t)(len >> 16);
    hdr[3] = (uint8_t)(len >> 8);
    hdr[4] = (uint8_t)(len);
    if (!write_all(fd, hdr, 5)) return false;
    if (len > 0 && payload != NULL) {
        if (!write_all(fd, payload, len)) return false;
    }
    return true;
}

static bool recv_frame(int fd, uint8_t *out_type, uint8_t **out_buf, uint32_t *out_len, int timeout_ms) {
    uint8_t hdr[5];
    if (!read_all_timeout(fd, hdr, 5, timeout_ms)) return false;
    uint8_t type = hdr[0];
    uint32_t len = ((uint32_t)hdr[1] << 24) | ((uint32_t)hdr[2] << 16) |
                   ((uint32_t)hdr[3] << 8) | (uint32_t)hdr[4];
    if (len > MAX_FRAME_BYTES) return false;
    uint8_t *buf = NULL;
    if (len > 0) {
        buf = (uint8_t *)malloc(len);
        if (!buf) return false;
        if (!read_all_timeout(fd, buf, len, timeout_ms)) {
            free(buf);
            return false;
        }
    }
    *out_type = type;
    *out_buf = buf;
    *out_len = len;
    return true;
}

static bool looks_like_image(const uint8_t *b, size_t len) {
    if (len < 12) return false;
    if (b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' && b[3] == 'G') return true;
    if (b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) return true;
    if (b[0] == 'G' && b[1] == 'I' && b[2] == 'F' && b[3] == '8') return true;
    if (b[0] == 'R' && b[1] == 'I' && b[2] == 'F' && b[3] == 'F' &&
        b[8] == 'W' && b[9] == 'E' && b[10] == 'B' && b[11] == 'P') return true;
    return false;
}

static bool ends_with_ci(const char *s, const char *suf) {
    size_t sl = strlen(s), fl = strlen(suf);
    if (sl < fl) return false;
    return strcasecmp(s + sl - fl, suf) == 0;
}

// ---- Scale-to-Zero on-demand Java worker management ----

typedef struct {
    pid_t pid;
    int to_worker;
    int from_worker;
    const char *classpath;
    const char *last_uri_file;
} JavaWorker;

static void worker_close(JavaWorker *w) {
    if (w->to_worker >= 0) { close(w->to_worker); w->to_worker = -1; }
    if (w->from_worker >= 0) { close(w->from_worker); w->from_worker = -1; }
    if (w->pid > 0) {
        int status = 0;
        if (waitpid(w->pid, &status, WNOHANG) == 0) {
            kill(w->pid, SIGTERM);
            for (int i = 0; i < 10; i++) {
                if (waitpid(w->pid, &status, WNOHANG) != 0) break;
                usleep(50000);
            }
            if (waitpid(w->pid, &status, WNOHANG) == 0) {
                kill(w->pid, SIGKILL);
                waitpid(w->pid, &status, 0);
            }
        }
        w->pid = -1;
    }
}

static void worker_reap_if_exited(JavaWorker *w) {
    if (w->pid > 0) {
        int status = 0;
        if (waitpid(w->pid, &status, WNOHANG) > 0) {
            if (w->to_worker >= 0) { close(w->to_worker); w->to_worker = -1; }
            if (w->from_worker >= 0) { close(w->from_worker); w->from_worker = -1; }
            w->pid = -1;
        }
    }
}

static bool worker_ensure(JavaWorker *w) {
    worker_reap_if_exited(w);
    if (w->pid > 0 && w->to_worker >= 0 && w->from_worker >= 0) {
        return true;
    }

    int p_in[2], p_out[2];
    if (pipe2(p_in, O_CLOEXEC) != 0) return false;
    if (pipe2(p_out, O_CLOEXEC) != 0) { close(p_in[0]); close(p_in[1]); return false; }

    pid_t pid = fork();
    if (pid < 0) {
        close(p_in[0]); close(p_in[1]); close(p_out[0]); close(p_out[1]);
        return false;
    }
    if (pid == 0) {
        dup2(p_in[0], STDIN_FILENO);
        dup2(p_out[1], STDOUT_FILENO);
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) { dup2(devnull, STDERR_FILENO); close(devnull); }
        close(p_in[0]); close(p_in[1]); close(p_out[0]); close(p_out[1]);
        setenv("CLASSPATH", w->classpath, 1);
        char idle_str[16];
        snprintf(idle_str, sizeof(idle_str), "%d", WORKER_IDLE_SEC);
        execl("/system/bin/app_process", "app_process",
              "-Xms2m", "-Xmx64m", "/", "FoldClipBridge",
              "worker", w->last_uri_file, idle_str, (char *)NULL);
        _exit(127);
    }

    close(p_in[0]);
    close(p_out[1]);
    w->pid = pid;
    w->to_worker = p_in[1];
    w->from_worker = p_out[0];

    uint8_t t = 0; uint8_t *b = NULL; uint32_t l = 0;
    if (!recv_frame(w->from_worker, &t, &b, &l, 8000)) {
        free(b);
        worker_close(w);
        return false;
    }
    free(b);
    return t == WMSG_NOOP;
}

static bool worker_call(JavaWorker *w, uint8_t req_type, const void *req_data, uint32_t req_len,
                        uint8_t *rep_type, uint8_t **rep_data, uint32_t *rep_len) {
    for (int attempt = 0; attempt < 2; attempt++) {
        if (!worker_ensure(w)) return false;
        if (send_frame(w->to_worker, req_type, req_data, req_len) &&
            recv_frame(w->from_worker, rep_type, rep_data, rep_len, 15000)) {
            return true;
        }
        worker_close(w);
    }
    return false;
}

// ---- TCP connection + Tailscale source verification + domain-separated mutual HMAC ----

static bool is_tailscale_ipv4(uint32_t host_order) {
    return (host_order & 0xFFC00000u) == 0x64400000u; // 100.64.0.0/10
}

static int connect_and_auth(const char *ip, int port, const uint8_t token[32], const char *version_tag) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof(one));
    unsigned int user_to = TCP_USER_TIMEOUT_MS;
    setsockopt(fd, IPPROTO_TCP, TCP_USER_TIMEOUT, &user_to, sizeof(user_to));
    struct timeval snd_tv = { .tv_sec = 15, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &snd_tv, sizeof(snd_tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip, &addr.sin_addr) != 1) { close(fd); return -1; }

    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    int r = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
    if (r < 0 && errno != EINPROGRESS) { close(fd); return -1; }
    if (r < 0) {
        struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
        int pr = poll(&pfd, 1, 5000);
        int soerr = 0; socklen_t slen = sizeof(soerr);
        if (pr <= 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &slen) < 0 || soerr != 0) {
            close(fd);
            return -1;
        }
    }
    fcntl(fd, F_SETFL, flags);

    // M3: Refuse to transmit anything if socket is not routed over Tailscale (100.64.0.0/10).
    struct sockaddr_in local_addr;
    socklen_t llen = sizeof(local_addr);
    if (getsockname(fd, (struct sockaddr *)&local_addr, &llen) != 0 ||
        !is_tailscale_ipv4(ntohl(local_addr.sin_addr.s_addr))) {
        close(fd);
        return -1;
    }

    // 1. Receive 32B server challenge
    uint8_t t = 0; uint8_t *chal = NULL; uint32_t clen = 0;
    if (!recv_frame(fd, &t, &chal, &clen, 5000) || t != MSG_AUTH_CHALLENGE || clen != 32) {
        free(chal); close(fd); return -1;
    }

    // 2. Send 32B HMAC(token, "c2s" || srv_nonce) || 32B cli_nonce || version_tag
    size_t vlen = version_tag ? strlen(version_tag) : 0;
    if (vlen > 64) vlen = 64;
    uint8_t resp[128];
    hmac_sha256_parts(token, 32, (const uint8_t *)"c2s", 3, chal, 32, resp);
    free(chal);
    int urand = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
    if (urand < 0 || read(urand, resp + 32, 32) != 32) {
        if (urand >= 0) close(urand);
        close(fd);
        return -1;
    }
    close(urand);
    if (vlen > 0) memcpy(resp + 64, version_tag, vlen);
    if (!send_frame(fd, MSG_AUTH_RESPONSE, resp, (uint32_t)(64 + vlen))) { close(fd); return -1; }

    // 3. Verify server mutual auth HMAC(token, "s2c" || cli_nonce)
    uint8_t *srv_mac = NULL; uint32_t mlen = 0;
    if (!recv_frame(fd, &t, &srv_mac, &mlen, 5000) || t != MSG_AUTH_OK || mlen != 32) {
        free(srv_mac); close(fd); return -1;
    }
    uint8_t expected[32];
    hmac_sha256_parts(token, 32, (const uint8_t *)"s2c", 3, resp + 32, 32, expected);
    bool ok = ct_equal32(srv_mac, expected);
    free(srv_mac);
    if (!ok) { close(fd); return -1; }

    return fd;
}

// ---- Native screenshot streaming (zero Java startup!) ----

static uint8_t g_last_img_hash[32];
static int64_t g_last_img_at = 0;

static bool dedupe_image_bytes(const uint8_t *data, size_t len) {
    uint8_t h[32];
    sha256_ctx c; sha256_init(&c); sha256_update(&c, data, len); sha256_final(&c, h);
    int64_t now = mono_ms();
    if (ct_equal32(h, g_last_img_hash) && (now - g_last_img_at) < 5000) {
        return true;
    }
    memcpy(g_last_img_hash, h, 32);
    g_last_img_at = now;
    return false;
}

static bool handle_screenshot_file(int sock, const char *dir, const char *name) {
    if (!name || name[0] == '\0' || name[0] == '.' || strncmp(name, "thumbnail_", 10) == 0) {
        return true;
    }
    if (!ends_with_ci(name, ".jpg") && !ends_with_ci(name, ".jpeg") &&
        !ends_with_ci(name, ".png") && !ends_with_ci(name, ".webp")) {
        return true;
    }
    char path[1024];
    int pn = snprintf(path, sizeof(path), "%s/%s", dir, name);
    if (pn <= 0 || (size_t)pn >= sizeof(path)) return true;

    usleep(250000);

    int f = open(path, O_RDONLY | O_CLOEXEC);
    if (f < 0) return true;
    struct stat st;
    if (fstat(f, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 12 || (uint64_t)st.st_size > MAX_IMAGE_BYTES) {
        close(f);
        return true;
    }
    size_t sz = (size_t)st.st_size;
    uint8_t *payload = (uint8_t *)malloc(1 + sz);
    if (!payload) { close(f); return true; }
    payload[0] = 1; // source = shot

    size_t got = 0;
    while (got < sz) {
        ssize_t n = read(f, payload + 1 + got, sz - got);
        if (n < 0) { if (errno == EINTR) continue; break; }
        if (n == 0) break;
        got += (size_t)n;
    }
    close(f);

    bool ok = true;
    if (got == sz && looks_like_image(payload + 1, sz) && !dedupe_image_bytes(payload + 1, sz)) {
        ok = send_frame(sock, MSG_FOLD_IMG, payload, (uint32_t)(1 + sz));
    }
    free(payload);
    return ok;
}

// ---- OTA validation, atomic fsync writes, metadata, and authenticated loopback health ----

static bool is_hex8(const char *s) {
    if (!s) return false;
    for (int i = 0; i < 8; i++) {
        char c = s[i];
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    }
    return true;
}

static bool is_safe_ver(const char *s, size_t len) {
    if (!s || len == 0 || len > 24) return false;
    for (size_t i = 0; i < len; i++) {
        char c = s[i];
        bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        if (!ok) return false;
    }
    return s[0] != '.';
}

static bool verify_ota_hmac(const uint8_t token[32], uint8_t msg_type,
                            const uint8_t *frame, uint32_t frame_len,
                            char out_id[32], const uint8_t **out_data, size_t *out_len) {
    // Frame format: [tag:32B][idLen:1B][id:idLen][payload...]
    if (!frame || frame_len < 34 || frame_len > MAX_OTA_BYTES + 64u) return false;
    uint8_t id_len = frame[32];
    if (id_len == 0 || id_len >= 32 || (uint32_t)(33 + id_len) >= frame_len) return false;
    memcpy(out_id, frame + 33, id_len);
    out_id[id_len] = '\0';
    const uint8_t *payload = frame + 33 + id_len;
    size_t plen = (size_t)(frame_len - 33 - id_len);

    uint8_t digest[32];
    sha256_ctx sc; sha256_init(&sc); sha256_update(&sc, payload, plen); sha256_final(&sc, digest);

    uint8_t hdr[4 + 32];
    hdr[0] = 'o'; hdr[1] = 't'; hdr[2] = 'a'; hdr[3] = msg_type;
    memcpy(hdr + 4, out_id, id_len);

    uint8_t expected[32];
    hmac_sha256_parts(token, 32, hdr, 4 + id_len, digest, 32, expected);
    if (!ct_equal32(frame, expected)) return false;

    *out_data = payload;
    *out_len = plen;
    return true;
}

static bool atomic_write_file(const char *final_path, const uint8_t *data, size_t len, mode_t mode) {
    char tmp[600];
    int n = snprintf(tmp, sizeof(tmp), "%s.tmp.%d", final_path, (int)getpid());
    if (n <= 0 || (size_t)n >= sizeof(tmp)) return false;
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode);
    if (fd < 0) return false;
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            unlink(tmp);
            return false;
        }
        off += (size_t)w;
    }
    if (fchmod(fd, mode) != 0 || fsync(fd) != 0) {
        close(fd);
        unlink(tmp);
        return false;
    }
    close(fd);
    if (rename(tmp, final_path) != 0) {
        unlink(tmp);
        return false;
    }
    return true;
}

static void copy_file_atomic(const char *src, const char *dst, mode_t mode) {
    int fd = open(src, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return;
    uint8_t buf[4096];
    ssize_t n = read(fd, buf, sizeof(buf));
    close(fd);
    if (n > 0) {
        atomic_write_file(dst, buf, (size_t)n, mode);
    }
}

static void cleanup_old_hashed_files(const char *prefix, const char *suffix, const char *keep_a, const char *keep_b) {
    DIR *d = opendir("/data/local/tmp");
    if (!d) return;
    size_t plen = strlen(prefix);
    size_t slen = strlen(suffix);
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        const char *name = de->d_name;
        size_t nlen = strlen(name);
        if (nlen != plen + 8 + slen) continue;
        if (strncmp(name, prefix, plen) != 0) continue;
        if (slen > 0 && strcmp(name + plen + 8, suffix) != 0) continue;
        if (!is_hex8(name + plen)) continue;
        if (keep_a && strcmp(name, keep_a) == 0) continue;
        if (keep_b && strcmp(name, keep_b) == 0) continue;
        char full[512];
        if (snprintf(full, sizeof(full), "/data/local/tmp/%s", name) < (int)sizeof(full)) {
            unlink(full);
        }
    }
    closedir(d);
}

static void cleanup_old_scrcpy_files(const char *keep_base) {
    DIR *d = opendir("/data/local/tmp");
    if (!d) return;
    const char *prefix = "fold-sync-scrcpy-";
    const char *suffix = ".jar";
    size_t plen = strlen(prefix), slen = strlen(suffix);
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        const char *name = de->d_name;
        size_t nlen = strlen(name);
        if (nlen <= plen + slen) continue;
        if (strncmp(name, prefix, plen) != 0) continue;
        if (strcmp(name + nlen - slen, suffix) != 0) continue;
        if (keep_base && strcmp(name, keep_base) == 0) continue;
        char full[512];
        if (snprintf(full, sizeof(full), "/data/local/tmp/%s", name) < (int)sizeof(full)) {
            unlink(full);
        }
    }
    closedir(d);
}

static void write_meta_file(const char *watch_bin, const char *bridge_jar, const char *scrcpy_jar,
                            uint32_t tx_add, int tx_args, const char *ver_tag, const char *build_fp) {
    char content[2560];
    int n = snprintf(content, sizeof(content),
                     "WATCH_BIN='%s'\nBRIDGE_JAR='%s'\nSCRCPY_JAR='%s'\n"
                     "TX_ADD='%u'\nTX_ARGS='%d'\nVER_TAG='%s'\nBUILD_FP='%s'\n",
                     watch_bin, bridge_jar, scrcpy_jar, tx_add, tx_args, ver_tag, build_fp);
    if (n > 0 && (size_t)n < sizeof(content)) {
        atomic_write_file("/data/local/tmp/fold-watch.meta",
                          (const uint8_t *)content, (size_t)n, 0644);
    }
}

static void parse_ver_tag(const char *ver_tag, char wh[9], char bh[9], char sv[32]) {
    snprintf(wh, 9, "00000000");
    snprintf(bh, 9, "00000000");
    snprintf(sv, 32, "v5.1");
    if (!ver_tag || !ver_tag[0]) return;
    const char *c1 = strchr(ver_tag, ':');
    if (!c1) return;
    if ((c1 - ver_tag) == 8 && is_hex8(ver_tag)) {
        memcpy(wh, ver_tag, 8);
        wh[8] = '\0';
    }
    const char *c2 = strchr(c1 + 1, ':');
    if (!c2) {
        if (strlen(c1 + 1) == 8 && is_hex8(c1 + 1)) {
            memcpy(bh, c1 + 1, 8);
            bh[8] = '\0';
        }
    } else {
        if ((c2 - (c1 + 1)) == 8 && is_hex8(c1 + 1)) {
            memcpy(bh, c1 + 1, 8);
            bh[8] = '\0';
        }
        size_t slen = strlen(c2 + 1);
        if (is_safe_ver(c2 + 1, slen)) {
            snprintf(sv, 32, "%s", c2 + 1);
        }
    }
}

static void stop_previous_instance(void) {
    FILE *pf = fopen("/data/local/tmp/fold-watch.pid", "r");
    if (!pf) return;
    int old_pid = 0;
    if (fscanf(pf, "%d", &old_pid) == 1 && old_pid > 1 && old_pid != (int)getpid()) {
        // M8: Verify /proc/<pid>/cmdline belongs to fold-watch before signaling.
        char cmd_path[64];
        snprintf(cmd_path, sizeof(cmd_path), "/proc/%d/cmdline", old_pid);
        int fd = open(cmd_path, O_RDONLY | O_CLOEXEC);
        if (fd >= 0) {
            char cmdline[256];
            ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
            close(fd);
            if (n > 0) {
                cmdline[n] = '\0';
                for (ssize_t i = 0; i < n; i++) {
                    if (cmdline[i] == '\0') cmdline[i] = ' ';
                }
                if (strstr(cmdline, "fold-watch") != NULL) {
                    kill((pid_t)old_pid, SIGTERM);
                    for (int i = 0; i < 20; i++) {
                        if (kill((pid_t)old_pid, 0) != 0 && errno == ESRCH) break;
                        usleep(50000);
                    }
                }
            }
        }
    }
    fclose(pf);
}

static int open_health_socket(void) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(HEALTH_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 4) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void serve_health_socket(int health_fd, const uint8_t token[32]) {
    if (health_fd < 0) return;
    for (;;) {
        int cfd = accept4(health_fd, NULL, NULL, SOCK_CLOEXEC);
        if (cfd < 0) break;
        uint8_t nonce[16];
        if (read_all_timeout(cfd, nonce, sizeof(nonce), 300)) {
            uint8_t mac[32];
            hmac_sha256_parts(token, 32, (const uint8_t *)"hlth", 4, nonce, sizeof(nonce), mac);
            (void)write_all(cfd, mac, sizeof(mac));
        }
        close(cfd);
    }
}

static const char *path_basename(const char *p) {
    const char *s = strrchr(p, '/');
    return s ? s + 1 : p;
}

// ---- Main ----

int main(int argc, char **argv) {
    if (argc < 9) {
        fprintf(stderr, "Usage: fold-watch <mac_ip> <port> <shot_dir> <scrcpy_jar> <bridge_jar> <last_uri_file> <tx_add> <tx_args> [ver_tag] [--daemon]\n");
        return 2;
    }

    const char *mac_ip = argv[1];
    int port = atoi(argv[2]);
    const char *shot_dir = argv[3];
    const char *scrcpy_jar_arg = argv[4];
    const char *bridge_jar_arg = argv[5];
    const char *last_uri_file = argv[6];
    uint32_t tx_add_listener = (uint32_t)atoi(argv[7]);
    int tx_arg_count = atoi(argv[8]);
    const char *version_tag = (argc >= 10 && strcmp(argv[9], "--daemon") != 0) ? argv[9] : "";
    bool daemon_mode = false;
    for (int i = 9; i < argc; i++) {
        if (strcmp(argv[i], "--daemon") == 0) daemon_mode = true;
    }

    // Read 64-hex-char (32-byte) shared secret from stdin and wipe immediately.
    char token_hex[128];
    if (!fgets(token_hex, sizeof(token_hex), stdin)) {
        fprintf(stderr, "missing token on stdin\n");
        return 2;
    }
    uint8_t token[32];
    if (hex_decode(token_hex, token, 32) != 32) {
        memset(token_hex, 0, sizeof(token_hex));
        fprintf(stderr, "invalid 32-byte hex token\n");
        return 2;
    }
    memset(token_hex, 0, sizeof(token_hex));

    // C1: --daemon READY pipe so parent prints STARTED only after child initialization succeeds.
    int ready_pipe[2] = { -1, -1 };
    if (daemon_mode) {
        if (pipe2(ready_pipe, O_CLOEXEC) != 0) return 7;
        pid_t dpid = fork();
        if (dpid < 0) return 7;
        if (dpid > 0) {
            close(ready_pipe[1]);
            char rbuf[16];
            struct pollfd rpfd = { .fd = ready_pipe[0], .events = POLLIN, .revents = 0 };
            int pr = poll(&rpfd, 1, 5000);
            ssize_t rn = (pr > 0) ? read(ready_pipe[0], rbuf, sizeof(rbuf) - 1) : 0;
            close(ready_pipe[0]);
            if (rn > 0) {
                rbuf[rn] = '\0';
                if (strncmp(rbuf, "OK", 2) == 0) {
                    printf("STARTED %d\n", (int)dpid);
                    fflush(stdout);
                    return 0;
                }
            }
            fprintf(stderr, "fold-watch daemon failed initialization\n");
            return 8;
        }
        close(ready_pipe[0]);
        setsid();
        int dn = open("/dev/null", O_RDWR);
        if (dn >= 0) {
            dup2(dn, STDIN_FILENO);
            dup2(dn, STDOUT_FILENO);
            dup2(dn, STDERR_FILENO);
            if (dn > 2) close(dn);
        }
    }

    signal(SIGPIPE, SIG_IGN);
    signal(SIGHUP, SIG_IGN);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);

    stop_previous_instance();

    char pid_str[32];
    int pid_n = snprintf(pid_str, sizeof(pid_str), "%d\n", (int)getpid());
    if (pid_n > 0) {
        atomic_write_file("/data/local/tmp/fold-watch.pid", (const uint8_t *)pid_str, (size_t)pid_n, 0644);
    }

    if (pipe2(g_clip_pipe, O_NONBLOCK | O_CLOEXEC) != 0) return 3;

    // Register native IClipboard listener via libbinder_ndk.so + DeathRecipient
    void *h = dlopen("libbinder_ndk.so", RTLD_NOW);
    if (!h) return 4;
    fn_checkService checkService = (fn_checkService)dlsym(h, "AServiceManager_checkService");
    fn_startThreadPool startPool = (fn_startThreadPool)dlsym(h, "ABinderProcess_startThreadPool");
    if (!checkService || !startPool) return 4;
    startPool();

    AIBinder *clipBinder = checkService("clipboard");
    if (!clipBinder) return 5;
    AIBinder_Class *clipCls = AIBinder_Class_define("android.content.IClipboard", binder_onCreate, binder_onDestroy, binder_dummy);
    if (!AIBinder_associateClass(clipBinder, clipCls)) return 5;

    // Exit cleanly if system_server restarts so FoldSyncBoot revives with fresh binder.
    fn_DeathRecipient_new drNew = (fn_DeathRecipient_new)dlsym(h, "AIBinder_DeathRecipient_new");
    fn_linkToDeath linkDeath = (fn_linkToDeath)dlsym(h, "AIBinder_linkToDeath");
    if (drNew && linkDeath) {
        AIBinder_DeathRecipient *dr = drNew(on_clipboard_service_died);
        if (dr) (void)linkDeath(clipBinder, dr, NULL);
    }

    AIBinder_Class *listenerCls = AIBinder_Class_define(
        "android.content.IOnPrimaryClipChangedListener", binder_onCreate, binder_onDestroy, binder_onClipChanged);
    AIBinder *listener = AIBinder_new(listenerCls, NULL);
    if (!listener) return 5;

    AParcel *in = NULL, *out = NULL;
    if (AIBinder_prepareTransaction(clipBinder, &in) != STATUS_OK) return 6;
    AParcel_writeStrongBinder(in, listener);
    AParcel_writeString(in, "com.android.shell", strlen("com.android.shell"));
    AParcel_writeString(in, NULL, -1);
    AParcel_writeInt32(in, 0);
    if (tx_arg_count >= 5) {
        AParcel_writeInt32(in, 0);
    }
    if (AIBinder_transact(clipBinder, tx_add_listener, &in, &out, 0) != STATUS_OK) return 6;
    AStatus *astatus = NULL;
    if (AParcel_readStatusHeader(out, &astatus) != STATUS_OK || !AStatus_isOk(astatus)) {
        if (astatus) AStatus_delete(astatus);
        AParcel_delete(out);
        return 6;
    }
    AStatus_delete(astatus);
    AParcel_delete(out);

    int ino_fd = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
    int ino_wd = -1;
    if (ino_fd >= 0) {
        ino_wd = inotify_add_watch(ino_fd, shot_dir, IN_CLOSE_WRITE | IN_MOVED_TO);
        (void)ino_wd;
    }

    // Authenticated loopback health listener (127.0.0.1:49877)
    int health_fd = open_health_socket();

    // H4: Capture Android ro.build.fingerprint so OS updates automatically trigger re-probe.
    char build_fp[PROP_VALUE_MAX + 1];
    memset(build_fp, 0, sizeof(build_fp));
    __system_property_get("ro.build.fingerprint", build_fp);

    char cur_watch_bin[512];
    char cur_bridge_jar[512];
    char cur_scrcpy_jar[512];
    char cur_ver_tag[64];
    snprintf(cur_watch_bin, sizeof(cur_watch_bin), "%s", argv[0]);
    snprintf(cur_bridge_jar, sizeof(cur_bridge_jar), "%s", bridge_jar_arg);
    snprintf(cur_scrcpy_jar, sizeof(cur_scrcpy_jar), "%s", scrcpy_jar_arg);
    snprintf(cur_ver_tag, sizeof(cur_ver_tag), "%s", version_tag);

    write_meta_file(cur_watch_bin, cur_bridge_jar, cur_scrcpy_jar,
                    tx_add_listener, tx_arg_count, cur_ver_tag, build_fp);

    // Signal --daemon parent that binder + inotify + health are initialized.
    if (ready_pipe[1] >= 0) {
        ssize_t wr = write(ready_pipe[1], "OK\n", 3);
        (void)wr;
        close(ready_pipe[1]);
        ready_pipe[1] = -1;
    }

    char classpath[1024];
    snprintf(classpath, sizeof(classpath), "%s:%s", cur_scrcpy_jar, cur_bridge_jar);
    JavaWorker worker = {
        .pid = -1, .to_worker = -1, .from_worker = -1,
        .classpath = classpath, .last_uri_file = last_uri_file
    };

    int backoff_sec = 1;
    int64_t suppress_clip_until = 0;

    while (!g_stop) {
        worker_reap_if_exited(&worker);
        if (health_fd < 0) health_fd = open_health_socket();
        serve_health_socket(health_fd, token);

        int sock = connect_and_auth(mac_ip, port, token, cur_ver_tag);
        if (sock < 0) {
            for (int s = 0; s < backoff_sec && !g_stop; s++) {
                if (health_fd >= 0) {
                    struct pollfd hpfd = { .fd = health_fd, .events = POLLIN, .revents = 0 };
                    if (poll(&hpfd, 1, 1000) > 0) serve_health_socket(health_fd, token);
                } else {
                    sleep(1);
                    health_fd = open_health_socket();
                }
                worker_reap_if_exited(&worker);
            }
            if (backoff_sec < 15) backoff_sec *= 2;
            continue;
        }

        // Drain stale events from offline period
        uint8_t drain[256];
        while (read(g_clip_pipe[0], drain, sizeof(drain)) > 0) {}
        if (ino_fd >= 0) { while (read(ino_fd, drain, sizeof(drain)) > 0) {} }

        backoff_sec = 1;
        int64_t last_rx = mono_ms();
        int64_t last_ping = mono_ms();
        bool alive = true;

        while (alive && !g_stop) {
            worker_reap_if_exited(&worker);
            if (health_fd < 0) health_fd = open_health_socket();

            int64_t now = mono_ms();
            if (now - last_rx > READ_TIMEOUT_SEC * 1000LL) {
                break;
            }
            int64_t next_ping_in = (last_ping + HEARTBEAT_SEC * 1000LL) - now;
            if (next_ping_in <= 0) {
                if (!send_frame(sock, MSG_PING, NULL, 0)) break;
                last_ping = now;
                next_ping_in = HEARTBEAT_SEC * 1000LL;
            }

            // H5: Sleep until next PING (or 30s if a warm Java worker needs reaping); zero 2s wakeups!
            int poll_ms = (int)(next_ping_in > 300000LL ? 300000LL : next_ping_in);
            if (worker.pid > 0 && poll_ms > 5000) poll_ms = 5000;
            if (health_fd < 0 && poll_ms > 15000) poll_ms = 15000;

            struct pollfd pfds[4];
            int nfds = 0;
            int idx_ino = -1;
            int idx_health = -1;
            pfds[nfds++] = (struct pollfd){ .fd = sock, .events = POLLIN, .revents = 0 };
            pfds[nfds++] = (struct pollfd){ .fd = g_clip_pipe[0], .events = POLLIN, .revents = 0 };
            if (ino_fd >= 0) {
                idx_ino = nfds;
                pfds[nfds++] = (struct pollfd){ .fd = ino_fd, .events = POLLIN, .revents = 0 };
            }
            if (health_fd >= 0) {
                idx_health = nfds;
                pfds[nfds++] = (struct pollfd){ .fd = health_fd, .events = POLLIN, .revents = 0 };
            }

            int pr = poll(pfds, nfds, poll_ms);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (pr == 0) continue;

            // 1. Incoming frame from Mac
            if (pfds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
                uint8_t t = 0; uint8_t *buf = NULL; uint32_t len = 0;
                if (!recv_frame(sock, &t, &buf, &len, 15000)) {
                    free(buf);
                    break;
                }
                last_rx = mono_ms();
                if (t == MSG_PING) {
                    alive = send_frame(sock, MSG_PONG, NULL, 0);
                } else if (t == MSG_PONG) {
                    // ok
                } else if (t == MSG_OTA_COMMIT) {
                    // C1: Mac confirmed new version connected cleanly -> remove .prev & older binaries
                    unlink("/data/local/tmp/fold-watch.meta.prev");
                    cleanup_old_hashed_files("fold-watch-", "", path_basename(cur_watch_bin), NULL);
                    cleanup_old_hashed_files("fold-clip-bridge-", ".jar", path_basename(cur_bridge_jar), NULL);
                    cleanup_old_scrcpy_files(path_basename(cur_scrcpy_jar));
                } else if (t == MSG_OTA_BRIDGE) {
                    char bh[32]; const uint8_t *pdata = NULL; size_t plen = 0;
                    if (verify_ota_hmac(token, t, buf, len, bh, &pdata, &plen) && strlen(bh) == 8 && is_hex8(bh)) {
                        char new_jar[512];
                        snprintf(new_jar, sizeof(new_jar), "/data/local/tmp/fold-clip-bridge-%s.jar", bh);
                        if (atomic_write_file(new_jar, pdata, plen, 0444)) {
                            worker_close(&worker);
                            char wh[9], old_bh[9], sv[32];
                            parse_ver_tag(cur_ver_tag, wh, old_bh, sv);
                            snprintf(cur_bridge_jar, sizeof(cur_bridge_jar), "%s", new_jar);
                            snprintf(classpath, sizeof(classpath), "%s:%s", cur_scrcpy_jar, cur_bridge_jar);
                            snprintf(cur_ver_tag, sizeof(cur_ver_tag), "%s:%s:%s", wh, bh, sv);
                            write_meta_file(cur_watch_bin, cur_bridge_jar, cur_scrcpy_jar,
                                            tx_add_listener, tx_arg_count, cur_ver_tag, build_fp);
                            alive = send_frame(sock, MSG_OTA_ACK, NULL, 0);
                        } else {
                            alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota bridge write failed", 23);
                        }
                    } else {
                        alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota bridge auth/format failed", 29);
                    }
                } else if (t == MSG_OTA_SCRCPY) {
                    char sv[32]; const uint8_t *pdata = NULL; size_t plen = 0;
                    if (verify_ota_hmac(token, t, buf, len, sv, &pdata, &plen) && is_safe_ver(sv, strlen(sv))) {
                        char new_jar[512];
                        snprintf(new_jar, sizeof(new_jar), "/data/local/tmp/fold-sync-scrcpy-%s.jar", sv);
                        if (atomic_write_file(new_jar, pdata, plen, 0444)) {
                            worker_close(&worker);
                            char wh[9], bh[9], old_sv[32];
                            parse_ver_tag(cur_ver_tag, wh, bh, old_sv);
                            snprintf(cur_scrcpy_jar, sizeof(cur_scrcpy_jar), "%s", new_jar);
                            snprintf(classpath, sizeof(classpath), "%s:%s", cur_scrcpy_jar, cur_bridge_jar);
                            snprintf(cur_ver_tag, sizeof(cur_ver_tag), "%s:%s:%s", wh, bh, sv);
                            write_meta_file(cur_watch_bin, cur_bridge_jar, cur_scrcpy_jar,
                                            tx_add_listener, tx_arg_count, cur_ver_tag, build_fp);
                            alive = send_frame(sock, MSG_OTA_ACK, NULL, 0);
                        } else {
                            alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota scrcpy write failed", 23);
                        }
                    } else {
                        alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota scrcpy auth/format failed", 29);
                    }
                } else if (t == MSG_OTA_WATCH) {
                    char wh[32]; const uint8_t *pdata = NULL; size_t plen = 0;
                    if (verify_ota_hmac(token, t, buf, len, wh, &pdata, &plen) && strlen(wh) == 8 && is_hex8(wh)) {
                        char new_bin[512];
                        snprintf(new_bin, sizeof(new_bin), "/data/local/tmp/fold-watch-%s", wh);
                        if (atomic_write_file(new_bin, pdata, plen, 0755)) {
                            char old_wh[9], bh[9], sv[32];
                            parse_ver_tag(cur_ver_tag, old_wh, bh, sv);
                            char new_ver[64];
                            snprintf(new_ver, sizeof(new_ver), "%s:%s:%s", wh, bh, sv);

                            // C1: Save A/B rollback backup BEFORE pointing meta to new binary; keep old binary!
                            copy_file_atomic("/data/local/tmp/fold-watch.meta", "/data/local/tmp/fold-watch.meta.prev", 0644);
                            write_meta_file(new_bin, cur_bridge_jar, cur_scrcpy_jar,
                                            tx_add_listener, tx_arg_count, new_ver, build_fp);
                            (void)send_frame(sock, MSG_OTA_ACK, NULL, 0);
                            free(buf);
                            buf = NULL;

                            // Keep all CLOEXEC fds open until execv succeeds so failure falls back cleanly!
                            int tpipe[2];
                            if (pipe(tpipe) == 0) {
                                char tline[66];
                                hex_encode32(token, tline);
                                tline[64] = '\n';
                                tline[65] = '\0';
                                ssize_t wr = write(tpipe[1], tline, 65);
                                (void)wr;
                                memset(tline, 0, sizeof(tline));
                                close(tpipe[1]);

                                int saved_stdin = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3);
                                dup2(tpipe[0], STDIN_FILENO);
                                if (tpipe[0] > STDIN_FILENO) close(tpipe[0]);

                                char port_s[16], tx_s[16], args_s[16];
                                snprintf(port_s, sizeof(port_s), "%d", port);
                                snprintf(tx_s, sizeof(tx_s), "%u", tx_add_listener);
                                snprintf(args_s, sizeof(args_s), "%d", tx_arg_count);
                                char *new_argv[] = {
                                    new_bin, (char *)mac_ip, port_s, (char *)shot_dir,
                                    cur_scrcpy_jar, cur_bridge_jar, (char *)last_uri_file,
                                    tx_s, args_s, new_ver, NULL
                                };
                                execv(new_bin, new_argv);

                                // execv failed -> restore stdin and A/B rollback meta, keep running old binary!
                                if (saved_stdin >= 0) {
                                    dup2(saved_stdin, STDIN_FILENO);
                                    close(saved_stdin);
                                }
                                copy_file_atomic("/data/local/tmp/fold-watch.meta.prev", "/data/local/tmp/fold-watch.meta", 0644);
                                unlink("/data/local/tmp/fold-watch.meta.prev");
                                alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota execv failed (rolled back)", 30);
                            }
                        } else {
                            alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota watch write failed", 22);
                        }
                    } else {
                        alive = send_frame(sock, MSG_ERR, (const uint8_t *)"ota watch auth/format failed", 28);
                    }
                } else if (t == MSG_MAC_TEXT || t == MSG_MAC_IMG) {
                    suppress_clip_until = mono_ms() + 1500;
                    uint8_t rt = 0; uint8_t *rb = NULL; uint32_t rl = 0;
                    uint8_t wreq = (t == MSG_MAC_TEXT) ? WMSG_SET_TEXT : WMSG_SET_IMG;
                    if (worker_call(&worker, wreq, buf, len, &rt, &rb, &rl)) {
                        if (rt == MSG_ERR && rb && rl > 0) {
                            alive = send_frame(sock, MSG_ERR, rb, rl);
                        } else {
                            alive = send_frame(sock, MSG_SET_ACK, NULL, 0);
                        }
                        free(rb);
                    } else {
                        alive = send_frame(sock, MSG_ERR, (const uint8_t *)"worker_call set failed", 22);
                    }
                    suppress_clip_until = mono_ms() + 800;
                }
                free(buf);
                if (!alive) break;
            }

            // 2. Native IClipboard callback triggered
            if (pfds[1].revents & POLLIN) {
                while (read(g_clip_pipe[0], drain, sizeof(drain)) > 0) {}
                if (g_stop) break;
                if (mono_ms() >= suppress_clip_until) {
                    uint8_t rt = 0; uint8_t *rb = NULL; uint32_t rl = 0;
                    if (worker_call(&worker, WMSG_READ_CLIP, NULL, 0, &rt, &rb, &rl)) {
                        if (rt == MSG_FOLD_TEXT && rb && rl > 0) {
                            alive = send_frame(sock, MSG_FOLD_TEXT, rb, rl);
                        } else if (rt == MSG_FOLD_IMG && rb && rl > 1) {
                            if (!dedupe_image_bytes(rb + 1, rl - 1)) {
                                alive = send_frame(sock, MSG_FOLD_IMG, rb, rl);
                            }
                        } else if (rt == MSG_ERR && rb && rl > 0) {
                            alive = send_frame(sock, MSG_ERR, rb, rl);
                        }
                        free(rb);
                    } else {
                        alive = send_frame(sock, MSG_ERR, (const uint8_t *)"worker_call read failed", 23);
                    }
                }
                if (!alive) break;
            }

            // 3. Kernel inotify new screenshot (handled purely in C, zero Java startup!)
            if (idx_ino >= 0 && (pfds[idx_ino].revents & POLLIN)) {
                char ibuf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
                ssize_t inlen;
                while ((inlen = read(ino_fd, ibuf, sizeof(ibuf))) > 0) {
                    ssize_t off = 0;
                    while (off < inlen) {
                        struct inotify_event *ev = (struct inotify_event *)(ibuf + off);
                        if (ev->len > 0) {
                            if (!handle_screenshot_file(sock, shot_dir, ev->name)) {
                                alive = false;
                                break;
                            }
                        }
                        off += (ssize_t)(sizeof(struct inotify_event) + ev->len);
                    }
                    if (!alive) break;
                }
            }

            // 4. Authenticated loopback health probe from FoldSyncBoot watchdog
            if (idx_health >= 0 && (pfds[idx_health].revents & POLLIN)) {
                serve_health_socket(health_fd, token);
            }
        }

        close(sock);
    }

    worker_close(&worker);
    if (ino_fd >= 0) close(ino_fd);
    if (health_fd >= 0) close(health_fd);
    close(g_clip_pipe[0]);
    close(g_clip_pipe[1]);
    memset(token, 0, sizeof(token));
    return 0;
}

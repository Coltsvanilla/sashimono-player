/*
 * media.c の試験 (画面なし)。SDL_AUDIODRIVER=dummy で動かす。
 *   media_test ファイル [字幕ファイル]
 * 再生 → 時計 → 一時停止 → シーク → 最後まで → (字幕) を順に調べ、結果を PASS/FAIL で出す。
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

int64_t sm_open(const uint8_t *path, int64_t *info);
void sm_close(int64_t h);
int64_t sm_error(uint8_t *dst, int64_t cap);
void sm_seek(int64_t h, double t);
void sm_pause(int64_t h);
void sm_play(int64_t h);
void sm_set_volume(int64_t h, double v);
double sm_clock(int64_t h);
double sm_duration(int64_t h);
int32_t sm_state(int64_t h);
void sm_select_audio(int64_t h, int32_t idx);
int32_t sm_tick(int64_t h);
double sm_frame_pts(int64_t h);
int32_t sm_frame_copy(int64_t h, uint8_t *dst, int64_t cap);
int32_t sm_cover_copy(int64_t h, uint8_t *dst, int64_t cap);
int32_t sm_sub_count(int64_t h);
void sm_sub_select(int64_t h, int32_t idx);
int32_t sm_sub_load(int64_t h, const uint8_t *path);
int32_t sm_sub_render(int64_t h, int32_t w, int32_t hh, double t, uint8_t *dst, int64_t cap);
int64_t sm_meta(int64_t h, int32_t kind, uint8_t *dst, int64_t cap);
int64_t sm_track_label(int64_t h, int32_t kind, int32_t idx, uint8_t *dst, int64_t cap);

static int fails;
#define CHECK(cond, ...) do { if (cond) printf("  PASS "); else { printf("  FAIL "); fails++; } printf(__VA_ARGS__); printf("\n"); } while (0)

static double now(void) { struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts); return ts.tv_sec + ts.tv_nsec / 1e9; }

/* sec 秒、16ms ごとに tick する。見せたフレームの数を返す */
static int run(int64_t h, double sec, uint8_t *buf, int64_t cap, int has_video) {
    double t0 = now(); int frames = 0;
    while (now() - t0 < sec) {
        if (sm_tick(h)) { if (has_video) sm_frame_copy(h, buf, cap); frames++; }
        struct timespec d = { 0, 16 * 1000 * 1000 }; nanosleep(&d, NULL);
    }
    return frames;
}

int main(int argc, char **argv) {
    if (argc < 2) { fprintf(stderr, "usage: media_test file [sub]\n"); return 2; }
    int64_t info[16];
    int64_t h = sm_open((const uint8_t *)argv[1], info);
    if (!h) { uint8_t e[256]; sm_error(e, sizeof e); printf("  FAIL open: %s\n", e); return 1; }
    int has_v = (int)info[0], vw = (int)info[1], vh = (int)info[2];
    printf("file %s\n  video=%d %dx%d fps=%.3f audio=%d (tracks %d, out %d) subs=%d dur=%.3fs cover=%d\n",
           argv[1], has_v, vw, vh, info[3] / 1000.0, (int)info[4], (int)info[5], (int)info[13], (int)info[6],
           info[7] / 1000.0, (int)info[8]);
    uint8_t s[256];
    for (int k = 0; k < 3; k++) { if (sm_meta(h, k, s, sizeof s) > 0) printf("  meta[%d]=%s\n", k, s); }
    for (int i = 0; i < info[5]; i++) { sm_track_label(h, 1, i, s, sizeof s); printf("  audio[%d]=%s\n", i, s); }
    for (int i = 0; i < info[6]; i++) { sm_track_label(h, 2, i, s, sizeof s); printf("  sub[%d]=%s\n", i, s); }

    int64_t cap = (int64_t)(vw > 0 ? vw : 1) * (vh > 0 ? vh : 1) * 4;
    uint8_t *buf = calloc(1, (size_t)cap + 16);
    double dur = sm_duration(h);

    if (info[8]) {
        uint8_t *cv = malloc((size_t)info[9] * info[10] * 4);
        CHECK(sm_cover_copy(h, cv, (int64_t)info[9] * info[10] * 4) == 1, "cover %lldx%lld", (long long)info[9], (long long)info[10]);
        free(cv);
    }

    /* 再生 */
    sm_play(h);
    double c0 = sm_clock(h), w0 = now();
    int fr = run(h, 1.2, buf, cap, has_v);
    double c1 = sm_clock(h), w1 = now();
    double rate = (c1 - c0) / (w1 - w0);
    CHECK(rate > 0.9 && rate < 1.1, "clock rate %.3f (clock %.3f -> %.3f)", rate, c0, c1);
    if (has_v) {
        double fps = info[3] / 1000.0;
        CHECK(fr >= (int)(fps * 1.2 * 0.7), "frames shown %d in 1.2 s (fps %.2f)", fr, fps);
        int nonblack = 0; for (int64_t i = 0; i < cap; i += 4) if (buf[i] | buf[i+1] | buf[i+2]) { nonblack = 1; break; }
        CHECK(nonblack, "frame has picture, alpha=%d", buf[3]);
        CHECK(sm_frame_pts(h) <= c1 + 0.05, "frame pts %.3f <= clock %.3f", sm_frame_pts(h), c1);
    }

    /* 一時停止 */
    sm_pause(h);
    double p0 = sm_clock(h); run(h, 0.5, buf, cap, has_v); double p1 = sm_clock(h);
    CHECK(p1 - p0 < 0.03 && p1 >= p0, "paused clock steady %.3f -> %.3f", p0, p1);
    CHECK(sm_state(h) == 1, "state paused");

    /* シーク (一時停止中) */
    if (dur > 2.0) {
        double tgt = dur * 0.5;
        sm_seek(h, tgt);
        int got = 0;
        double t0 = now();
        while (now() - t0 < 3.0 && !got) { got = sm_tick(h); struct timespec d = {0, 10*1000*1000}; nanosleep(&d, NULL); }
        if (has_v) {
            CHECK(got, "frame after paused seek (%.3f s)", now() - t0);
            if (got) {
                sm_frame_copy(h, buf, cap);
                CHECK(sm_frame_pts(h) >= tgt - 0.001 && sm_frame_pts(h) < tgt + 1.5, "seek frame pts %.3f (target %.3f)", sm_frame_pts(h), tgt);
            }
        }
        double sc = sm_clock(h);
        CHECK(sc >= tgt - 0.01 && sc < tgt + 0.2, "clock after seek %.3f (target %.3f)", sc, tgt);
        sm_play(h);
        double q0 = sm_clock(h);
        run(h, 0.8, buf, cap, has_v);
        double q1 = sm_clock(h);
        CHECK(q1 - q0 > 0.6 && q1 - q0 < 1.0, "clock after seek advances %.3f -> %.3f", q0, q1);
    }

    /* 音声トラックの切り替え */
    if (info[5] >= 2) {
        sm_play(h);
        sm_seek(h, 0.5); run(h, 0.3, buf, cap, has_v);
        sm_select_audio(h, 1);
        double a0 = sm_clock(h); run(h, 0.8, buf, cap, has_v); double a1 = sm_clock(h);
        CHECK(a0 >= 0.4 && a1 - a0 > 0.6 && a1 - a0 < 1.0, "audio track switch keeps the clock moving %.3f -> %.3f", a0, a1);
        sm_select_audio(h, 0);
        run(h, 0.3, buf, cap, has_v);
        CHECK(sm_clock(h) > a1, "switch back");
    }

    /* 音量 (落ちないこと) */
    sm_set_volume(h, 0.5); sm_set_volume(h, 1.0);

    /* 最後まで */
    if (dur > 1.5) {
        sm_seek(h, dur - 0.6);
        double t0 = now();
        while (now() - t0 < 6.0 && sm_state(h) != 2) run(h, 0.1, buf, cap, has_v);
        CHECK(sm_state(h) == 2, "ended after %.2f s (state %d, clock %.3f / %.3f)", now() - t0, sm_state(h), sm_clock(h), dur);
        /* 終わったあとの再生 = 頭から */
        sm_play(h);
        run(h, 0.5, buf, cap, has_v);
        CHECK(sm_state(h) == 0 && sm_clock(h) < 1.5, "replay from start: state %d clock %.3f", sm_state(h), sm_clock(h));
    }

    /* 字幕 */
    if (argc > 2) {
        int idx = sm_sub_load(h, (const uint8_t *)argv[2]);
        CHECK(idx >= 0, "external subtitle loaded as track %d (count %d)", idx, sm_sub_count(h));
    }
    int ns = sm_sub_count(h);
    for (int i = 0; i < ns; i++) {
        sm_sub_select(h, i);
        int W = 640, H = 360;
        uint8_t *ov = calloc(1, (size_t)W * H * 4);
        int seen = 0; double at = -1;
        for (double t = 0.2; t < (dur > 0 ? dur : 5.0); t += 0.25) {
            int r = sm_sub_render(h, W, H, t, ov, (int64_t)W * H * 4);
            if (r == 1) {
                long a = 0; for (int k = 3; k < W * H * 4; k += 4) a += ov[k] ? 1 : 0;
                if (a > 50) {
                    long white = 0, dark = 0;
                    for (int k = 0; k < W * H * 4; k += 4) {
                        if (ov[k+3] > 200 && ov[k] > 200 && ov[k+1] > 200 && ov[k+2] > 200) white++;
                        if (ov[k+3] > 200 && ov[k] < 60 && ov[k+1] < 60 && ov[k+2] < 60) dark++;
                    }
                    printf("  info subtitle pixels: %ld shown, %ld opaque white, %ld opaque dark\n", a, white, dark);
                    seen = 1; at = t; break;
                }
            }
        }
        sm_track_label(h, 2, i, s, sizeof s);
        CHECK(seen, "subtitle track %d (%s) rendered pixels at t=%.2f", i, s, at);
        free(ov);
    }
    sm_sub_select(h, -1);

    sm_close(h);
    free(buf);
    printf(fails ? "RESULT: %d FAIL\n" : "RESULT: ALL PASS\n", fails);
    return fails ? 1 : 0;
}

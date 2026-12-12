/*
 * media.c : 指物の動画・音楽プレーヤーの「C の薄い層」
 *
 * FFmpeg (demux / decode / swscale / swresample) と libass (字幕) を呼び、
 * 音は SDL3 の audio stream に流す。Goose から呼べるよう、渡すものは
 *   ・整数・浮動小数 (ハンドルは int64)
 *   ・ポインタ (先頭バイトへの参照) と長さ
 * だけにしてある (Goose の extern fn は、別にコンパイルした C には
 * Goose の型の宣言が見えないため)。
 *
 * スレッド: 読み込みと復号は 1 本の作業スレッド。呼び出しは全部メインスレッドから。
 * 時計: 音があれば「音の時計」(積んだ音の終わり − まだ鳴っていない分)が基準。
 *       音が無い (または音の出力を開けない) ときは壁時計。
 */
#define _GNU_SOURCE
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <time.h>
#include <stdarg.h>
#include <pthread.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/samplefmt.h>
#include <libavutil/mathematics.h>
#include <libswscale/swscale.h>
#include <libswresample/swresample.h>
#include <ass/ass.h>

/* ---- SDL3 (静的にリンクされている)。ヘッダ無しで必要な分だけ宣言する ---- */
typedef struct SDL_AudioStream SDL_AudioStream;
typedef struct { uint32_t format; int channels; int freq; } SDL_AudioSpec;
#define SM_SDL_INIT_AUDIO 0x00000010u
#define SM_SDL_AUDIO_F32 0x8120u
#define SM_SDL_DEFAULT_PLAYBACK 0xFFFFFFFFu
extern bool SDL_InitSubSystem(uint32_t flags);
extern SDL_AudioStream *SDL_OpenAudioDeviceStream(uint32_t devid, const SDL_AudioSpec *spec,
        void (*cb)(void *, SDL_AudioStream *, int, int), void *userdata);
extern bool SDL_PutAudioStreamData(SDL_AudioStream *s, const void *buf, int len);
extern int SDL_GetAudioStreamQueued(SDL_AudioStream *s);
extern bool SDL_ResumeAudioStreamDevice(SDL_AudioStream *s);
extern bool SDL_PauseAudioStreamDevice(SDL_AudioStream *s);
extern bool SDL_ClearAudioStream(SDL_AudioStream *s);
extern bool SDL_SetAudioStreamGain(SDL_AudioStream *s, float gain);
extern void SDL_DestroyAudioStream(SDL_AudioStream *s);

#define A_RATE 48000
#define A_BPS  8                 /* F32 × 2ch = 8 バイト / サンプル */
#define VQ_CAP 40
#define VQ_SOFT 6                /* ここまでためたら、音が足りていれば読むのをやめる */
#define VQ_HARD 24               /* 音が足りなくても、ここで読むのをやめる */
#define MAX_SUBS 32
#define MAX_AST 16

typedef struct { AVFrame *f; double pts; } VItem;
typedef struct {
    ASS_Track *trk;
    AVCodecContext *dec;
    AVRational tb;
    char label[200];
} Sub;

typedef struct Player {
    AVFormatContext *fmt;
    double start, duration;

    int vst, vw, vh;             /* vst < 0: 映像なし (または表紙だけ) */
    double fps;
    AVCodecContext *vdec;
    AVRational vtb;
    struct SwsContext *sws;
    int sws_cs, sws_range;       /* 直近に設定した色空間 */

    int ast[MAX_AST], n_ast, ast_cur;   /* 音声ストリーム (fmt のストリーム番号) と、いま使っているものの添字 */
    AVCodecContext *adec;
    AVRational atb;
    SwrContext *swr;
    int swr_rate, swr_fmt;
    AVChannelLayout swr_layout;
    float *abuf; size_t abuf_cap;       /* 変換後の音の置き場 (作業スレッドだけが使う) */
    double a_next; int a_next_valid;    /* 作業スレッドだけが使う */

    Sub subs[MAX_SUBS]; int n_sub, n_sub_embedded;
    int *sub_of_stream;                 /* ストリーム番号 → subs の添字 (無ければ -1) */
    int sub_sel;
    ASS_Library *al; ASS_Renderer *ar;
    pthread_mutex_t am;                 /* libass 用 (トラックもレンダラも) */
    int sub_last_sel, sub_last_w, sub_last_h;

    uint8_t *cover; int cover_w, cover_h;

    SDL_AudioStream *as; int audio_mode;

    pthread_t th; int th_started;
    pthread_mutex_t mu; pthread_cond_t cv;
    int quit, seek_req, gen, a_switch;
    double seek_target;
    int seeking, eof, a_eof, want_first, paused, a_wall, ended;
    double a_end_pts, last_vpts, anchor_media, anchor_time;
    double wd_q, wd_t;                  /* 音の出力が止まっていないかの見張り (clock_locked) */
    VItem vq[VQ_CAP]; int vq_head, vq_count;
    AVFrame *cur; double cur_pts;
    float volume;
} Player;

void sm_close(int64_t h);
void sm_seek(int64_t h, double t);

static char g_err[256];
static void set_err(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt); vsnprintf(g_err, sizeof g_err, fmt, ap); va_end(ap);
}
static double mono_now(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec + ts.tv_nsec / 1e9;
}
static Player *P(int64_t h) { return (Player *)(intptr_t)h; }

/* ------------------------------------------------------------------ 時計 */

static double audio_buffered(Player *p) {            /* 積んであってまだ鳴っていない秒数 */
    if (!p->as) return 0;
    int q = SDL_GetAudioStreamQueued(p->as);
    return q > 0 ? (double)q / (A_BPS * A_RATE) : 0;
}

static double clock_locked(Player *p) {
    double c;
    if (p->seeking) {
        c = p->seek_target;
    } else if (p->audio_mode && !p->a_wall) {
        double q = audio_buffered(p);
        c = p->a_end_pts - q;
        /* 見張り: 積んだ音がずっと減らない (出力の機器が動かない、Bluetooth が切れた、など) なら、
           音をあきらめて壁時計に移る。映像が止まったままにならないように */
        double nw = mono_now();
        if (p->paused || p->wd_t == 0 || q > p->wd_q + 0.005 || q < p->wd_q - 0.02) {
            p->wd_q = q; p->wd_t = nw;
        } else if (q > 0.1 && nw - p->wd_t > 2.0) {
            p->audio_mode = 0; p->a_wall = 1;
            p->anchor_media = c; p->anchor_time = nw;
            if (p->as) { SDL_ClearAudioStream(p->as); SDL_PauseAudioStreamDevice(p->as); }
            return c < 0 ? 0 : c;
        }
        if (p->a_eof && q <= 0) {                       /* 音が先に終わった: 以後は壁時計 */
            p->a_wall = 1; p->anchor_media = p->a_end_pts; p->anchor_time = mono_now();
            c = p->a_end_pts;
        }
    } else {
        c = p->paused ? p->anchor_media : p->anchor_media + (mono_now() - p->anchor_time);
    }
    if (p->duration > 0 && c > p->duration) c = p->duration;
    return c < 0 ? 0 : c;
}

/* ------------------------------------------------------------------ 字幕 */

static void ass_quiet(int level, const char *fmt, va_list va, void *d) { (void)level; (void)fmt; (void)va; (void)d; }

static bool is_text_sub(const AVCodecParameters *cp) {
    const AVCodecDescriptor *d = avcodec_descriptor_get(cp->codec_id);
    return d && (d->props & AV_CODEC_PROP_TEXT_SUB);
}

static void make_label(char *dst, size_t cap, const AVStream *st) {
    const AVDictionaryEntry *l = av_dict_get(st->metadata, "language", NULL, 0);
    const AVDictionaryEntry *t = av_dict_get(st->metadata, "title", NULL, 0);
    snprintf(dst, cap, "%s%s%s%s(%s)",
             l ? l->value : "", l ? " " : "", t ? t->value : "", t ? " " : "",
             avcodec_get_name(st->codecpar->codec_id));
}

/* 字幕のストリームを開き、libass のトラックを作って s に入れる */
static int sub_open_stream(Player *p, AVStream *st, Sub *s) {
    const AVCodec *c = avcodec_find_decoder(st->codecpar->codec_id);
    if (!c) return -1;
    AVCodecContext *ctx = avcodec_alloc_context3(c);
    if (!ctx) return -1;
    avcodec_parameters_to_context(ctx, st->codecpar);
    ctx->pkt_timebase = st->time_base;
    if (avcodec_open2(ctx, c, NULL) < 0) { avcodec_free_context(&ctx); return -1; }
    ASS_Track *t = ass_new_track(p->al);
    if (!t) { avcodec_free_context(&ctx); return -1; }
    if (ctx->subtitle_header && ctx->subtitle_header_size > 0)
        ass_process_codec_private(t, (char *)ctx->subtitle_header, ctx->subtitle_header_size);
    s->trk = t; s->dec = ctx; s->tb = st->time_base;
    return 0;
}

/* 字幕のパケットを 1 つ復号して libass に渡す (start は秒、コンテナの開始時刻) */
static void sub_feed(Player *p, Sub *s, AVPacket *pk, double start) {
    AVSubtitle sub; int got = 0;
    if (avcodec_decode_subtitle2(s->dec, &sub, &got, pk) < 0 || !got) return;
    if (pk->pts != AV_NOPTS_VALUE) {
        int64_t t0 = av_rescale_q(pk->pts, s->tb, (AVRational){1, 1000}) - (int64_t)llround(start * 1000);
        int64_t dur = pk->duration > 0 ? av_rescale_q(pk->duration, s->tb, (AVRational){1, 1000})
                                       : (int64_t)sub.end_display_time;
        if (dur <= 0) dur = 4000;
        pthread_mutex_lock(&p->am);
        for (unsigned i = 0; i < sub.num_rects; i++) {
            AVSubtitleRect *r = sub.rects[i];
            if (r->type == SUBTITLE_ASS && r->ass)
                ass_process_chunk(s->trk, r->ass, (int)strlen(r->ass), t0, dur);
        }
        pthread_mutex_unlock(&p->am);
    }
    avsubtitle_free(&sub);
}

/* ------------------------------------------------------------------ 復号 */

static int open_audio_dec(Player *p, int idx) {
    if (p->adec) avcodec_free_context(&p->adec);
    AVStream *st = p->fmt->streams[p->ast[idx]];
    const AVCodec *c = avcodec_find_decoder(st->codecpar->codec_id);
    if (!c) return -1;
    AVCodecContext *ctx = avcodec_alloc_context3(c);
    avcodec_parameters_to_context(ctx, st->codecpar);
    ctx->pkt_timebase = st->time_base;
    if (avcodec_open2(ctx, c, NULL) < 0) { avcodec_free_context(&ctx); return -1; }
    p->adec = ctx; p->atb = st->time_base; p->ast_cur = idx;
    for (int i = 0; i < p->n_ast; i++)
        p->fmt->streams[p->ast[i]]->discard = (i == idx && p->audio_mode) ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
    if (p->swr) swr_free(&p->swr);
    return 0;
}

static int ensure_swr(Player *p, AVFrame *fr) {
    if (p->swr && p->swr_rate == fr->sample_rate && p->swr_fmt == fr->format &&
        av_channel_layout_compare(&p->swr_layout, &fr->ch_layout) == 0)
        return 0;
    swr_free(&p->swr);
    AVChannelLayout out, in;
    av_channel_layout_default(&out, 2);
    if (fr->ch_layout.order == AV_CHANNEL_ORDER_UNSPEC) av_channel_layout_default(&in, fr->ch_layout.nb_channels);
    else av_channel_layout_copy(&in, &fr->ch_layout);
    int r = swr_alloc_set_opts2(&p->swr, &out, AV_SAMPLE_FMT_FLT, A_RATE, &in, fr->format, fr->sample_rate, 0, NULL);
    if (r >= 0) r = swr_init(p->swr);
    av_channel_layout_uninit(&out);
    if (r < 0) { swr_free(&p->swr); av_channel_layout_uninit(&in); return -1; }
    av_channel_layout_uninit(&p->swr_layout);
    p->swr_layout = in; p->swr_rate = fr->sample_rate; p->swr_fmt = fr->format;
    return 0;
}

static void push_audio(Player *p, const float *buf, int n, double pts, int gen) {
    pthread_mutex_lock(&p->mu);
    if (!p->quit && gen == p->gen && p->as) {
        SDL_PutAudioStreamData(p->as, buf, n * A_BPS);
        p->a_end_pts = pts + (double)n / A_RATE;
        p->seeking = 0;
    }
    pthread_mutex_unlock(&p->mu);
}

static void dec_audio(Player *p, AVPacket *pk, AVFrame *fr, int gen, double discard_until) {
    if (!p->adec) return;
    if (avcodec_send_packet(p->adec, pk) < 0 && pk) return;
    while (avcodec_receive_frame(p->adec, fr) == 0) {
        if (ensure_swr(p, fr) < 0) { av_frame_unref(fr); continue; }
        double pts = fr->pts != AV_NOPTS_VALUE ? fr->pts * av_q2d(p->atb) - p->start
                                               : (p->a_next_valid ? p->a_next : 0);
        if (p->a_next_valid && fabs(pts - p->a_next) < 0.1) pts = p->a_next;   /* 小さな揺れはならす */
        int cap = swr_get_out_samples(p->swr, fr->nb_samples);
        if (cap < 0) cap = fr->nb_samples * 2 + 4096;
        size_t need = (size_t)cap * 2 * sizeof(float);
        if (need > p->abuf_cap) { p->abuf = realloc(p->abuf, need); p->abuf_cap = need; }
        uint8_t *outp = (uint8_t *)p->abuf;
        int n = swr_convert(p->swr, &outp, cap, (const uint8_t **)fr->extended_data, fr->nb_samples);
        av_frame_unref(fr);
        if (n <= 0) continue;
        p->a_next = pts + (double)n / A_RATE; p->a_next_valid = 1;
        const float *src = p->abuf;
        if (pts + (double)n / A_RATE <= discard_until) continue;            /* シーク先より前は捨てる */
        if (pts < discard_until) {
            int skip = (int)((discard_until - pts) * A_RATE);
            if (skip >= n) continue;
            src += skip * 2; n -= skip; pts += (double)skip / A_RATE;
        }
        push_audio(p, src, n, pts, gen);
    }
}

static void push_video(Player *p, AVFrame *fr, double pts, int gen) {
    pthread_mutex_lock(&p->mu);
    while (p->vq_count >= VQ_CAP && !p->quit && gen == p->gen)
        pthread_cond_wait(&p->cv, &p->mu);
    if (!p->quit && gen == p->gen) {
        VItem *it = &p->vq[(p->vq_head + p->vq_count) % VQ_CAP];
        it->f = av_frame_alloc();
        av_frame_move_ref(it->f, fr);
        it->pts = pts;
        p->vq_count++;
        p->last_vpts = pts;
        if (p->seeking && !p->audio_mode) {
            p->seeking = 0; p->anchor_media = p->seek_target; p->anchor_time = mono_now();
        }
    } else {
        av_frame_unref(fr);
    }
    pthread_mutex_unlock(&p->mu);
}

static void dec_video(Player *p, AVPacket *pk, AVFrame *fr, int gen, double discard_until, double *vnext) {
    if (!p->vdec) return;
    if (avcodec_send_packet(p->vdec, pk) < 0 && pk) return;
    while (avcodec_receive_frame(p->vdec, fr) == 0) {
        double pts = fr->best_effort_timestamp != AV_NOPTS_VALUE
                     ? fr->best_effort_timestamp * av_q2d(p->vtb) - p->start : *vnext;
        *vnext = pts + (p->fps > 0 ? 1.0 / p->fps : 0.04);
        if (pts < discard_until - 0.0005) { av_frame_unref(fr); continue; }
        push_video(p, fr, pts, gen);
    }
}

static void do_seek(Player *p, double tgt, int a_switch) {
    if (a_switch >= 0 && a_switch < p->n_ast && a_switch != p->ast_cur) open_audio_dec(p, a_switch);
    int64_t ts = (int64_t)((tgt + p->start) * AV_TIME_BASE);
    if (av_seek_frame(p->fmt, -1, ts, AVSEEK_FLAG_BACKWARD) < 0) {
        /* シークできない入力。先頭に戻す試みだけして先へ進む */
        av_seek_frame(p->fmt, -1, (int64_t)(p->start * AV_TIME_BASE), AVSEEK_FLAG_BACKWARD);
    }
    if (p->vdec) avcodec_flush_buffers(p->vdec);
    if (p->adec) avcodec_flush_buffers(p->adec);
    p->a_next_valid = 0;
    pthread_mutex_lock(&p->am);
    for (int i = 0; i < p->n_sub_embedded; i++) {
        avcodec_flush_buffers(p->subs[i].dec);
        ass_flush_events(p->subs[i].trk);
    }
    pthread_mutex_unlock(&p->am);
}

static void timed_wait(Player *p, int ms) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    ts.tv_nsec += (long)ms * 1000000L;
    if (ts.tv_nsec >= 1000000000L) { ts.tv_sec++; ts.tv_nsec -= 1000000000L; }
    pthread_cond_timedwait(&p->cv, &p->mu, &ts);
}

static void *worker(void *arg) {
    Player *p = arg;
    AVPacket *pk = av_packet_alloc();
    AVFrame *fr = av_frame_alloc();
    int my_gen = 0; double discard_until = -1, vnext = 0;
    pthread_mutex_lock(&p->mu);
    for (;;) {
        if (p->quit) break;
        if (p->seek_req) {
            double tgt = p->seek_target; int sw = p->a_switch;
            p->a_switch = -1; p->seek_req = 0; my_gen = p->gen;
            pthread_mutex_unlock(&p->mu);
            do_seek(p, tgt, sw);
            discard_until = tgt; vnext = tgt;
            pthread_mutex_lock(&p->mu);
            continue;
        }
        if (p->eof) { timed_wait(p, 50); continue; }
        {   /* 先読みの量 */
            double ab = audio_buffered(p);
            int need_v = p->vst >= 0 && p->vq_count < VQ_SOFT;
            int need_a = p->audio_mode && ab < 0.3;
            int nothing = p->vst < 0 && !p->audio_mode;      /* 見るものが無い入力は読み切る */
            if (!nothing && ((!need_v && !need_a) || p->vq_count >= VQ_HARD || ab > 5.0)) {
                timed_wait(p, 15); continue;
            }
        }
        pthread_mutex_unlock(&p->mu);
        int r = av_read_frame(p->fmt, pk);
        if (r < 0) {
            if (r == AVERROR(EAGAIN)) { pthread_mutex_lock(&p->mu); continue; }
            if (p->vdec) dec_video(p, NULL, fr, my_gen, discard_until, &vnext);
            if (p->adec && p->audio_mode) dec_audio(p, NULL, fr, my_gen, discard_until);
            pthread_mutex_lock(&p->mu);
            if (my_gen == p->gen && !p->seek_req) {
                p->eof = 1; p->a_eof = 1;
                p->seeking = 0;                                /* シーク先が末尾の先だった場合に時計を解放 */
            }
            continue;
        }
        int si = pk->stream_index;
        if (si == p->vst) dec_video(p, pk, fr, my_gen, discard_until, &vnext);
        else if (p->audio_mode && p->n_ast > 0 && si == p->ast[p->ast_cur]) dec_audio(p, pk, fr, my_gen, discard_until);
        else if (si >= 0 && si < (int)p->fmt->nb_streams && p->sub_of_stream[si] >= 0)
            sub_feed(p, &p->subs[p->sub_of_stream[si]], pk, p->start);
        av_packet_unref(pk);
        pthread_mutex_lock(&p->mu);
    }
    pthread_mutex_unlock(&p->mu);
    av_packet_free(&pk);
    av_frame_free(&fr);
    return NULL;
}

/* ------------------------------------------------------------------ 開く・閉じる */

static void vq_clear_locked(Player *p) {
    while (p->vq_count > 0) {
        av_frame_free(&p->vq[p->vq_head].f);
        p->vq_head = (p->vq_head + 1) % VQ_CAP; p->vq_count--;
    }
    p->vq_head = 0;
}

static int to_rgba(struct SwsContext **sws, const AVFrame *f, int dw, int dh, uint8_t *dst, int *cs_cache, int *rg_cache) {
    struct SwsContext *old = *sws;
    *sws = sws_getCachedContext(old, f->width, f->height, f->format, dw, dh, AV_PIX_FMT_RGBA, SWS_BILINEAR, NULL, NULL, NULL);
    if (!*sws) return -1;
    int cs;
    switch (f->colorspace) {
        case AVCOL_SPC_BT709: cs = SWS_CS_ITU709; break;
        case AVCOL_SPC_BT470BG: case AVCOL_SPC_SMPTE170M: cs = SWS_CS_ITU601; break;
        case AVCOL_SPC_BT2020_NCL: case AVCOL_SPC_BT2020_CL: cs = SWS_CS_BT2020; break;
        default: cs = f->height >= 720 ? SWS_CS_ITU709 : SWS_CS_ITU601;
    }
    int rg = f->color_range == AVCOL_RANGE_JPEG;
    if (*sws != old || cs != *cs_cache || rg != *rg_cache) {
        sws_setColorspaceDetails(*sws, sws_getCoefficients(cs), rg, sws_getCoefficients(SWS_CS_DEFAULT), 1, 0, 1 << 16, 1 << 16);
        *cs_cache = cs; *rg_cache = rg;
    }
    uint8_t *dp[4] = { dst, NULL, NULL, NULL };
    int dl[4] = { dw * 4, 0, 0, 0 };
    sws_scale(*sws, (const uint8_t *const *)f->data, f->linesize, 0, f->height, dp, dl);
    return 0;
}

static void load_cover(Player *p, AVStream *st) {
    const AVCodec *c = avcodec_find_decoder(st->codecpar->codec_id);
    if (!c || st->attached_pic.size <= 0) return;
    AVCodecContext *ctx = avcodec_alloc_context3(c);
    avcodec_parameters_to_context(ctx, st->codecpar);
    AVFrame *fr = av_frame_alloc();
    if (avcodec_open2(ctx, c, NULL) >= 0 && avcodec_send_packet(ctx, &st->attached_pic) >= 0) {
        avcodec_send_packet(ctx, NULL);
        if (avcodec_receive_frame(ctx, fr) == 0 && fr->width > 0 && fr->height > 0) {
            uint8_t *buf = malloc((size_t)fr->width * fr->height * 4);
            struct SwsContext *sws = NULL; int cs = -1, rg = -1;
            if (buf && to_rgba(&sws, fr, fr->width, fr->height, buf, &cs, &rg) == 0) {
                p->cover = buf; p->cover_w = fr->width; p->cover_h = fr->height;
            } else free(buf);
            sws_freeContext(sws);
        }
    }
    av_frame_free(&fr);
    avcodec_free_context(&ctx);
}

/*
 * 開く。成功でハンドル (0 以外)、失敗で 0 (理由は sm_error)。
 * info は 16 個の int64:
 *   0 映像あり 1 幅 2 高さ 3 fps×1000 4 音声あり 5 音声トラック数 6 字幕トラック数
 *   7 長さ(ms) 8 表紙あり 9 表紙の幅 10 表紙の高さ 11 いまの音声トラック 12 いまの字幕(-1=なし)
 *   13 音を実際に出せる
 */
int64_t sm_open(const uint8_t *path, int64_t *info) {
    static int once;
    if (!once) { once = 1; av_log_set_level(AV_LOG_ERROR); }
    Player *p = calloc(1, sizeof *p);
    if (!p) { set_err("memory"); return 0; }
    p->vst = -1; p->sub_sel = -1; p->sub_last_sel = -2; p->volume = 1.0f; p->paused = 1;
    p->a_switch = -1; p->want_first = 1;
    pthread_mutex_init(&p->mu, NULL); pthread_mutex_init(&p->am, NULL);
    pthread_condattr_t ca; pthread_condattr_init(&ca); pthread_condattr_setclock(&ca, CLOCK_MONOTONIC);
    pthread_cond_init(&p->cv, &ca); pthread_condattr_destroy(&ca);

    int r = avformat_open_input(&p->fmt, (const char *)path, NULL, NULL);
    if (r < 0) { char b[128]; av_strerror(r, b, sizeof b); set_err("開けません: %s", b); goto fail; }
    if (avformat_find_stream_info(p->fmt, NULL) < 0) { set_err("中身を読めません"); goto fail; }
    p->start = p->fmt->start_time != AV_NOPTS_VALUE ? p->fmt->start_time / (double)AV_TIME_BASE : 0;
    p->duration = p->fmt->duration > 0 ? p->fmt->duration / (double)AV_TIME_BASE : 0;
    unsigned ns = p->fmt->nb_streams;
    p->sub_of_stream = malloc((ns ? ns : 1) * sizeof(int));
    for (unsigned i = 0; i < ns; i++) { p->sub_of_stream[i] = -1; p->fmt->streams[i]->discard = AVDISCARD_ALL; }

    /* 映像 (表紙の画像だけのものは、映像ではなく表紙として扱う) */
    for (unsigned i = 0; i < ns; i++) {
        AVStream *st = p->fmt->streams[i];
        if (st->codecpar->codec_type != AVMEDIA_TYPE_VIDEO) continue;
        if (st->disposition & AV_DISPOSITION_ATTACHED_PIC) { if (!p->cover) load_cover(p, st); continue; }
        if (p->vst >= 0) continue;
        const AVCodec *c = avcodec_find_decoder(st->codecpar->codec_id);
        if (!c) continue;
        AVCodecContext *ctx = avcodec_alloc_context3(c);
        avcodec_parameters_to_context(ctx, st->codecpar);
        ctx->pkt_timebase = st->time_base;
        ctx->thread_count = 0;
        if (avcodec_open2(ctx, c, NULL) < 0) { avcodec_free_context(&ctx); continue; }
        p->vst = (int)i; p->vdec = ctx; p->vtb = st->time_base;
        p->vw = ctx->width; p->vh = ctx->height;
        AVRational fr = av_guess_frame_rate(p->fmt, st, NULL);
        p->fps = fr.num > 0 && fr.den > 0 ? av_q2d(fr) : 0;
        st->discard = AVDISCARD_DEFAULT;
    }
    if (p->vst >= 0 && (p->vw <= 0 || p->vh <= 0)) { set_err("映像の大きさが分かりません"); goto fail; }

    /* 音声 */
    int best_a = av_find_best_stream(p->fmt, AVMEDIA_TYPE_AUDIO, -1, -1, NULL, 0);
    for (unsigned i = 0; i < ns && p->n_ast < MAX_AST; i++) {
        AVStream *st = p->fmt->streams[i];
        if (st->codecpar->codec_type != AVMEDIA_TYPE_AUDIO || !avcodec_find_decoder(st->codecpar->codec_id)) continue;
        if ((int)i == best_a) p->ast_cur = p->n_ast;
        p->ast[p->n_ast++] = (int)i;
    }
    if (p->n_ast > 0) {
        if (SDL_InitSubSystem(SM_SDL_INIT_AUDIO)) {
            SDL_AudioSpec spec = { SM_SDL_AUDIO_F32, 2, A_RATE };
            p->as = SDL_OpenAudioDeviceStream(SM_SDL_DEFAULT_PLAYBACK, &spec, NULL, NULL);
        }
        if (p->as) { SDL_PauseAudioStreamDevice(p->as); p->audio_mode = 1; }
        if (open_audio_dec(p, p->ast_cur) < 0) p->audio_mode = 0;
    }
    if (p->vst < 0 && !p->audio_mode && !p->cover) {
        set_err(p->n_ast > 0 ? "音の出力を開けません" : "再生できる映像も音もありません"); goto fail;
    }

    /* 字幕 (文字のものだけ) */
    p->al = ass_library_init();
    if (p->al) {
        ass_set_message_cb(p->al, ass_quiet, NULL);
        for (unsigned i = 0; i < ns; i++) {                      /* 添付フォント (mkv など) */
            AVStream *st = p->fmt->streams[i];
            if (st->codecpar->codec_type != AVMEDIA_TYPE_ATTACHMENT || st->codecpar->extradata_size <= 0) continue;
            const AVDictionaryEntry *fn = av_dict_get(st->metadata, "filename", NULL, 0);
            ass_add_font(p->al, fn ? fn->value : "attached", (char *)st->codecpar->extradata, st->codecpar->extradata_size);
        }
        p->ar = ass_renderer_init(p->al);
        if (p->ar) ass_set_fonts(p->ar, NULL, "sans-serif", ASS_FONTPROVIDER_AUTODETECT, NULL, 1);
        for (unsigned i = 0; i < ns && p->n_sub < MAX_SUBS && p->ar; i++) {
            AVStream *st = p->fmt->streams[i];
            if (st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE || !is_text_sub(st->codecpar)) continue;
            Sub *s = &p->subs[p->n_sub];
            if (sub_open_stream(p, st, s) < 0) continue;
            make_label(s->label, sizeof s->label, st);
            p->sub_of_stream[i] = p->n_sub;
            st->discard = AVDISCARD_DEFAULT;
            p->n_sub++;
        }
        p->n_sub_embedded = p->n_sub;
    }

    if (info) {
        for (int i = 0; i < 16; i++) info[i] = 0;
        info[0] = p->vst >= 0; info[1] = p->vw; info[2] = p->vh;
        info[3] = (int64_t)llround(p->fps * 1000);
        info[4] = p->n_ast > 0; info[5] = p->n_ast; info[6] = p->n_sub;
        info[7] = (int64_t)llround(p->duration * 1000);
        info[8] = p->cover != NULL; info[9] = p->cover_w; info[10] = p->cover_h;
        info[11] = p->ast_cur; info[12] = p->sub_sel; info[13] = p->audio_mode;
    }
    p->anchor_media = 0; p->anchor_time = mono_now();
    if (pthread_create(&p->th, NULL, worker, p) != 0) { set_err("スレッドを作れません"); goto fail; }
    p->th_started = 1;
    return (int64_t)(intptr_t)p;
fail:
    sm_close((int64_t)(intptr_t)p);
    return 0;
}

void sm_close(int64_t h) {
    Player *p = P(h);
    if (!p) return;
    if (p->th_started) {
        pthread_mutex_lock(&p->mu); p->quit = 1; pthread_cond_broadcast(&p->cv); pthread_mutex_unlock(&p->mu);
        pthread_join(p->th, NULL);
    }
    if (p->as) { SDL_DestroyAudioStream(p->as); p->as = NULL; }
    vq_clear_locked(p);
    av_frame_free(&p->cur);
    sws_freeContext(p->sws);
    swr_free(&p->swr); av_channel_layout_uninit(&p->swr_layout); free(p->abuf);
    avcodec_free_context(&p->vdec); avcodec_free_context(&p->adec);
    for (int i = 0; i < p->n_sub; i++) {
        if (p->subs[i].dec) avcodec_free_context(&p->subs[i].dec);
        if (p->subs[i].trk) ass_free_track(p->subs[i].trk);
    }
    if (p->ar) ass_renderer_done(p->ar);
    if (p->al) ass_library_done(p->al);
    free(p->sub_of_stream); free(p->cover);
    if (p->fmt) avformat_close_input(&p->fmt);
    pthread_mutex_destroy(&p->mu); pthread_mutex_destroy(&p->am); pthread_cond_destroy(&p->cv);
    free(p);
}

int64_t sm_error(uint8_t *dst, int64_t cap) {
    int64_t n = (int64_t)strlen(g_err);
    if (cap <= 0) return n;
    if (n > cap - 1) n = cap - 1;
    memcpy(dst, g_err, (size_t)n); dst[n] = 0;
    return n;
}

/* ------------------------------------------------------------------ 操作 */

void sm_seek(int64_t h, double t) {
    Player *p = P(h);
    pthread_mutex_lock(&p->mu);
    if (t < 0) t = 0;
    if (p->duration > 0 && t > p->duration) t = p->duration;
    p->seek_target = t; p->seek_req = 1; p->gen++;
    vq_clear_locked(p);
    p->want_first = 1; p->seeking = 1; p->eof = 0; p->a_eof = 0; p->a_wall = 0; p->ended = 0;
    if (p->as) SDL_ClearAudioStream(p->as);
    p->a_end_pts = t; p->anchor_media = t; p->anchor_time = mono_now();
    pthread_cond_broadcast(&p->cv);
    pthread_mutex_unlock(&p->mu);
}

void sm_pause(int64_t h) {
    Player *p = P(h);
    pthread_mutex_lock(&p->mu);
    if (!p->paused) {
        p->anchor_media = clock_locked(p);
        p->paused = 1;
        if (p->as) SDL_PauseAudioStreamDevice(p->as);
    }
    pthread_mutex_unlock(&p->mu);
}

void sm_play(int64_t h) {
    Player *p = P(h);
    if (p->ended) sm_seek(h, 0);
    pthread_mutex_lock(&p->mu);
    if (p->paused) {
        p->anchor_time = mono_now();
        p->paused = 0;
        if (p->as && p->audio_mode) SDL_ResumeAudioStreamDevice(p->as);
    }
    pthread_mutex_unlock(&p->mu);
}

void sm_set_volume(int64_t h, double v) {
    Player *p = P(h);
    if (v < 0) v = 0;
    if (v > 2) v = 2;
    p->volume = (float)v;
    if (p->as) SDL_SetAudioStreamGain(p->as, p->volume);
}

double sm_clock(int64_t h) {
    Player *p = P(h);
    pthread_mutex_lock(&p->mu);
    double c = clock_locked(p);
    pthread_mutex_unlock(&p->mu);
    return c;
}

double sm_duration(int64_t h) { return P(h)->duration; }

/* 0 = 再生中, 1 = 一時停止, 2 = 最後まで来た */
int32_t sm_state(int64_t h) {
    Player *p = P(h);
    return p->ended ? 2 : (p->paused ? 1 : 0);
}

/* 音声トラックの切り替え (いまの位置から) */
void sm_select_audio(int64_t h, int32_t idx) {
    Player *p = P(h);
    if (idx < 0 || idx >= p->n_ast || !p->audio_mode || idx == p->ast_cur) return;
    pthread_mutex_lock(&p->mu);
    double c = clock_locked(p);
    p->a_switch = idx;
    pthread_mutex_unlock(&p->mu);
    sm_seek(h, c);
}

/* ------------------------------------------------------------------ 映像 */

/* 新しく見せるフレームがあれば 1 (そのあと sm_frame_copy)。最後まで来たら state が 2 になる */
int32_t sm_tick(int64_t h) {
    Player *p = P(h);
    int got = 0;
    pthread_mutex_lock(&p->mu);
    double t = clock_locked(p);
    while (p->vq_count > 0) {
        VItem *it = &p->vq[p->vq_head];
        if (!(p->want_first || it->pts <= t + 0.002)) break;
        if (p->cur) av_frame_free(&p->cur);
        p->cur = it->f; p->cur_pts = it->pts; it->f = NULL;
        p->vq_head = (p->vq_head + 1) % VQ_CAP; p->vq_count--;
        p->want_first = 0; got = 1;
    }
    if (got) pthread_cond_broadcast(&p->cv);
    if (!p->ended && p->eof && p->vq_count == 0 && !p->seeking) {
        double end_t = p->last_vpts;
        if (p->audio_mode && p->a_end_pts > end_t) end_t = p->a_end_pts;
        if (p->duration > 0 && end_t > p->duration) end_t = p->duration;
        if (t >= end_t - 0.03) {
            p->ended = 1;
            if (!p->paused) { p->anchor_media = t; p->paused = 1; if (p->as) SDL_PauseAudioStreamDevice(p->as); }
        }
    }
    pthread_mutex_unlock(&p->mu);
    return got;
}

double sm_frame_pts(int64_t h) { return P(h)->cur_pts; }

/* いまのフレームを RGBA (映像の大きさ w*h*4 バイト) にして dst に書く。1=書いた, 0=まだ無い, -1=置き場が小さい */
int32_t sm_frame_copy(int64_t h, uint8_t *dst, int64_t cap) {
    Player *p = P(h);
    if (!p->cur) return 0;
    if (cap < (int64_t)p->vw * p->vh * 4) return -1;
    return to_rgba(&p->sws, p->cur, p->vw, p->vh, dst, &p->sws_cs, &p->sws_range) == 0 ? 1 : 0;
}

int32_t sm_cover_copy(int64_t h, uint8_t *dst, int64_t cap) {
    Player *p = P(h);
    if (!p->cover) return 0;
    size_t n = (size_t)p->cover_w * p->cover_h * 4;
    if (cap < (int64_t)n) return -1;
    memcpy(dst, p->cover, n);
    return 1;
}

/* ------------------------------------------------------------------ 字幕 */

int32_t sm_sub_count(int64_t h) { return P(h)->n_sub; }

void sm_sub_select(int64_t h, int32_t idx) {
    Player *p = P(h);
    p->sub_sel = (idx >= 0 && idx < p->n_sub) ? idx : -1;
}

/* 外部の字幕ファイル (srt / ass / vtt など) を全部読み込んで、トラックとして足す。足した番号 (失敗は -1) */
int32_t sm_sub_load(int64_t h, const uint8_t *path) {
    Player *p = P(h);
    if (!p->al || !p->ar || p->n_sub >= MAX_SUBS) return -1;
    AVFormatContext *fc = NULL;
    if (avformat_open_input(&fc, (const char *)path, NULL, NULL) < 0) return -1;
    int idx = -1;
    if (avformat_find_stream_info(fc, NULL) >= 0) {
        for (unsigned i = 0; i < fc->nb_streams; i++) {
            AVStream *st = fc->streams[i];
            if (st->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE || !is_text_sub(st->codecpar)) continue;
            Sub s; memset(&s, 0, sizeof s);
            pthread_mutex_lock(&p->am);
            int ok = sub_open_stream(p, st, &s);
            pthread_mutex_unlock(&p->am);
            if (ok < 0) break;
            const char *base = strrchr((const char *)path, '/');
            base = base ? base + 1 : (const char *)path;
            snprintf(s.label, sizeof s.label, "%s", base);
            AVPacket *pk = av_packet_alloc();
            while (av_read_frame(fc, pk) >= 0) {
                if (pk->stream_index == (int)i) sub_feed(p, &s, pk, 0);
                av_packet_unref(pk);
            }
            av_packet_free(&pk);
            p->subs[p->n_sub] = s;
            idx = p->n_sub++;
            break;
        }
    }
    avformat_close_input(&fc);
    return idx;
}

/*
 * 字幕を w×h の透明な RGBA (非乗算アルファ) に描く。時刻 t は秒。
 * 戻り値: 1 = dst を書き換えた, 0 = 前と同じ (dst はそのまま), -1 = 置き場が小さい
 */
int32_t sm_sub_render(int64_t h, int32_t w, int32_t hh, double t, uint8_t *dst, int64_t cap) {
    Player *p = P(h);
    if (w <= 0 || hh <= 0 || cap < (int64_t)w * hh * 4) return -1;
    int force = p->sub_last_sel != p->sub_sel || p->sub_last_w != w || p->sub_last_h != hh;
    p->sub_last_sel = p->sub_sel; p->sub_last_w = w; p->sub_last_h = hh;
    if (p->sub_sel < 0 || !p->ar) {
        if (!force) return 0;
        memset(dst, 0, (size_t)w * hh * 4);
        return 1;
    }
    pthread_mutex_lock(&p->am);
    ass_set_frame_size(p->ar, w, hh);
    ass_set_storage_size(p->ar, p->vw > 0 ? p->vw : w, p->vh > 0 ? p->vh : hh);
    int change = 0;
    ASS_Image *img = ass_render_frame(p->ar, p->subs[p->sub_sel].trk, (long long)llround(t * 1000), &change);
    if (!force && change == 0) { pthread_mutex_unlock(&p->am); return 0; }
    memset(dst, 0, (size_t)w * hh * 4);
    for (; img; img = img->next) {
        unsigned col = img->color;
        unsigned cr = col >> 24, cg = (col >> 16) & 255, cb = (col >> 8) & 255, ca = 255 - (col & 255);
        for (int y = 0; y < img->h; y++) {
            int dy = img->dst_y + y;
            if (dy < 0 || dy >= hh) continue;
            const uint8_t *src = img->bitmap + (size_t)y * img->stride;
            for (int x = 0; x < img->w; x++) {
                int dx = img->dst_x + x;
                if (dx < 0 || dx >= w) continue;
                unsigned sa = src[x] * ca / 255;
                if (!sa) continue;
                uint8_t *d = dst + ((size_t)dy * w + dx) * 4;
                unsigned da = d[3];
                unsigned oa = sa + da * (255 - sa) / 255;
                unsigned dw = da * (255 - sa) / 255;
                d[0] = (uint8_t)((cr * sa + d[0] * dw) / oa);
                d[1] = (uint8_t)((cg * sa + d[1] * dw) / oa);
                d[2] = (uint8_t)((cb * sa + d[2] * dw) / oa);
                d[3] = (uint8_t)oa;
            }
        }
    }
    pthread_mutex_unlock(&p->am);
    return 1;
}

/* ------------------------------------------------------------------ 文字の情報 */

static int64_t copy_str(const char *s, uint8_t *dst, int64_t cap) {
    int64_t n = s ? (int64_t)strlen(s) : 0;
    if (cap <= 0) return n;
    if (n > cap - 1) n = cap - 1;
    if (n > 0) memcpy(dst, s, (size_t)n);
    dst[n] = 0;
    return n;
}

/* kind: 0=タイトル 1=アーティスト 2=アルバム */
int64_t sm_meta(int64_t h, int32_t kind, uint8_t *dst, int64_t cap) {
    Player *p = P(h);
    static const char *keys[3] = { "title", "artist", "album" };
    if (kind < 0 || kind > 2) return 0;
    const AVDictionaryEntry *e = av_dict_get(p->fmt->metadata, keys[kind], NULL, 0);
    if (!e && kind == 1) e = av_dict_get(p->fmt->metadata, "album_artist", NULL, 0);
    for (unsigned i = 0; i < p->fmt->nb_streams && !e; i++)
        e = av_dict_get(p->fmt->streams[i]->metadata, keys[kind], NULL, 0);
    return copy_str(e ? e->value : NULL, dst, cap);
}

/* kind: 1=音声 2=字幕。ラベルは「言語 タイトル (コーデック)」 */
int64_t sm_track_label(int64_t h, int32_t kind, int32_t idx, uint8_t *dst, int64_t cap) {
    Player *p = P(h);
    char buf[200] = "";
    if (kind == 1 && idx >= 0 && idx < p->n_ast) make_label(buf, sizeof buf, p->fmt->streams[p->ast[idx]]);
    else if (kind == 2 && idx >= 0 && idx < p->n_sub) snprintf(buf, sizeof buf, "%s", p->subs[idx].label);
    return copy_str(buf, dst, cap);
}

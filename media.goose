// 指物プレーヤーの「中身」: FFmpeg(読み込みと復号)、libass(字幕)、PulseAudio(音)を、C の層なしで呼ぶ。
// (以前は media.c にあった。Goose の extern で共有ライブラリを直接呼ぶ。構造体の中の位置は ffconst.goose)
//
// 作業は 3 つに分ける。Goose の作業スレッドは、メモリを共有せず、型ごとの待ち行列(qput / qget)で
// 値を渡し合う。FFmpeg のものはポインタ(u64)のまま渡せる。
//   ・メイン: 窓と操作、時計、映像の変換(swscale)、字幕(libass)。ここにだけ、状態(M)がある
//   ・復号(decoder): ファイルを読んで、映像と音と字幕に復号する。映像は AVFrame のまま、音は 48 kHz の
//     ステレオの f32 にして送る。字幕は ASS の文字列で送る
//   ・音(audio_worker): 受け取った音を libpulse-simple に書く(書くのは、鳴らす速さまで止まる)。
//     書いたあとに、いまスピーカーから出ている音の時刻(= 書いた終わり − 遅れ)をメインに知らせる
// 時計: 音があれば、その「いま鳴っている時刻」が基準。音が無い(または出力を開けない)ときは壁時計。
// 「世代(gen)」: シークのたびに増やす。古い世代の映像・音・字幕は、受け取った側が捨てる。

import std;
import os;
import cmem;
import ffconst;
import ffmpeg;

let A_RATE: i32 = 48000;
let A_BPS: i64 = 8;                   // f32 × 2ch = 8 バイト / サンプル
let MAX_AST: i64 = 16;
let MAX_SUBS: i64 = 32;
let VQ_CAP: i64 = 36;                 // メイン側にためる映像の数

// ---- 待ち行列に載せる値(平らなものだけ) ----

struct DCmd { kind: i32, gen: i32, a: i32, t: f64 }                    // kind: 1 シーク(a は音声の切り替え先または -1)、3 終わり
struct DEvt { kind: i32, gen: i32 }                                     // kind: 1 ファイルの終わりまで読んだ
struct VFrame { gen: i32, pts: f64, f: u64 }                            // f は AVFrame*(メインが解放する)
struct SubEv { gen: i32, track: i32, t0: i64, dur: i64, text: u8[>..] } // ASS の 1 行
struct AChunk { gen: i32, kind: i32, pts: f64, n: i32, data: f32[>..] } // kind: 0 音、1 終わり。data は n × 2ch
struct ACmd { kind: i32, gen: i32, serial: i32, v: f64 }                // kind: 1 止める、2 続ける、3 捨てて世代を変える、4 音量、5 終わり
struct AClk { gen: i32, serial: i32, eof: i32, media_pts: f64, end_pts: f64, t: f64 }

struct DInit {
    fmt: u64, vst: i32, vdec: u64, vtb: f64, fps: f64, start: f64,
    audio_mode: i32, ast_cur: i32, n_ast: i32, ast: i32[16],
    n_sub: i32, sub_stream: i32[32], sub_dec: u64[32], sub_tb: f64[32],
    gen: i32,
}

// ================================================================== 音

thread_fn audio_worker(pa: u64) {
    var paused = false;
    var vol: f32 = 1.0;
    var gen: i32 = 0;
    var serial: i32 = 0;
    var end_pts = 0.0;
    var err: i32 = 0;
    loop {
        loop {
            let c, ok = qpoll<ACmd>();
            if !ok { break; }
            if c.kind == 5 { return; }
            else if c.kind == 1 { paused = true; pa_simple_flush(pa, err); }
            else if c.kind == 2 { paused = false; serial = c.serial; }
            else if c.kind == 3 { gen = c.gen; pa_simple_flush(pa, err); }
            else if c.kind == 4 { vol = c.v as f32; }
        }
        if paused { sleep_ms(8); continue; }
        var ch, ok = qget<AChunk>(10);
        if !ok || ch.gen != gen { continue; }
        if ch.kind == 1 {
            // 終わり: 鳴り終わるのを待ってから知らせる
            let lat = pa_simple_get_latency(pa, err) as f64 / 1000000.0;
            qput(AClk { gen: gen, serial: serial, eof: 1, media_pts: end_pts, end_pts: end_pts, t: clock() + lat });
            continue;
        }
        if vol != 1.0 { for i in ch.data.len { ch.data[i] = ch.data[i] * vol; } }
        pa_simple_write(pa, ch.data[0], (ch.n as i64 * A_BPS) as u64, err);
        end_pts = ch.pts + ch.n as f64 / A_RATE as f64;
        let lat = pa_simple_get_latency(pa, err) as f64 / 1000000.0;
        qput(AClk { gen: gen, serial: serial, eof: 0, media_pts: end_pts - lat, end_pts: end_pts, t: clock() });
    }
}

// ================================================================== 復号

struct Dc {
    fmt: u64, vst: i32, vdec: u64, vtb: f64, fps: f64, start: f64,
    audio_mode: bool, ast: i32[16], n_ast: i32, ast_cur: i32, adec: u64, atb: f64,
    swr: u64, swr_rate: i32, swr_fmt: i32, raw_layout: u64, in_layout: u64, out_layout: u64,
    outp: u64, obuf: u64, ocap: i64,
    a_next: f64, a_next_valid: bool,
    n_sub: i32, sub_stream: i32[32], sub_dec: u64[32], sub_tb: f64[32], sub: u64,
    gen: i32, discard_until: f64, vnext: f64,
    pk: u64, fr: u64,
    eof: bool, quit: bool, has_cmd: bool, cmd: DCmd,
}

// 命令が来ていれば取っておく(来ていたら true)。送り出しで待っている間に、シークと終わりを取りこぼさないため
fn poll_cmd(d: Dc&) -> bool {
    if d.has_cmd { return true; }
    let c, ok = qpoll<DCmd>();
    if ok { d.cmd = c; d.has_cmd = true; }
    return ok;
}

fn put_video(d: Dc&, v: VFrame) -> bool {
    while !qput(v) {
        if poll_cmd(d) { var f = v.f; av_frame_free(f); return false; }
        sleep_ms(4);
    }
    return true;
}

fn put_audio(d: Dc&, a: AChunk&) -> bool {
    while !qput(a) {
        if poll_cmd(d) { return false; }
        sleep_ms(4);
    }
    return true;
}

fn put_evt(d: Dc&, e: DEvt) -> bool {
    while !qput(e) {
        if poll_cmd(d) { return false; }
        sleep_ms(4);
    }
    return true;
}

fn put_sub(d: Dc&, s: SubEv&) -> bool {
    while !qput(s) {
        if poll_cmd(d) { return false; }
        sleep_ms(4);
    }
    return true;
}

fn stream_at(d: Dc&, i: i64) -> u64 {
    return rd_u64(rd_u64(d.fmt + O_FMT_STREAMS) + (i * 8) as u64);
}

fn open_audio_dec(d: Dc&, idx: i32) -> bool {
    if d.adec != 0 { avcodec_free_context(d.adec); d.adec = 0; }
    let st = stream_at(d, d.ast[idx] as i64);
    let par = rd_u64(st + O_ST_CODECPAR);
    let codec = avcodec_find_decoder(rd_i32(par + O_CP_CODEC_ID));
    if codec == 0 { return false; }
    var ctx = avcodec_alloc_context3(codec);
    avcodec_parameters_to_context(ctx, par);
    var tb: Rat = Rat { num: 0, den: 1 };
    let tbn = rd_i32(st + O_ST_TIME_BASE);
    let tbd = rd_i32(st + O_ST_TIME_BASE + 4);
    wr_i32(ctx + O_CTX_PKT_TIMEBASE, tbn);
    wr_i32(ctx + O_CTX_PKT_TIMEBASE + 4, tbd);
    if avcodec_open2(ctx, codec, 0) < 0 { avcodec_free_context(ctx); return false; }
    d.adec = ctx;
    d.atb = tbn as f64 / tbd as f64;
    d.ast_cur = idx;
    for i in d.n_ast as i64 {
        let s = stream_at(d, d.ast[i] as i64);
        wr_i32(s + O_ST_DISCARD, if i == idx as i64 && d.audio_mode { AVDISCARD_NONE_I as i32 } else { AVDISCARD_ALL_I as i32 });
    }
    if d.swr != 0 { swr_free(d.swr); d.swr = 0; }
    return true;
}

fn ensure_swr(d: Dc&) -> bool {
    let lay = d.fr + O_FR_CH_LAYOUT;
    let rate = rd_i32(d.fr + O_FR_SAMPLE_RATE);
    let fmt = rd_i32(d.fr + O_FR_FORMAT);
    if d.swr != 0 && d.swr_rate == rate && d.swr_fmt == fmt && av_channel_layout_compare(d.raw_layout, lay) == 0 {
        return true;
    }
    if d.swr != 0 { swr_free(d.swr); d.swr = 0; }
    av_channel_layout_uninit(d.raw_layout);
    av_channel_layout_uninit(d.in_layout);
    av_channel_layout_copy(d.raw_layout, lay);
    if rd_i32(lay + O_CHL_ORDER) == AV_CH_ORDER_UNSPEC as i32 {
        av_channel_layout_default(d.in_layout, rd_i32(lay + O_CHL_NB_CHANNELS));
    } else {
        av_channel_layout_copy(d.in_layout, lay);
    }
    var s: u64 = 0;
    var r = swr_alloc_set_opts2(s, d.out_layout, AV_SAMPLE_FMT_FLT_I as i32, A_RATE, d.in_layout, fmt, rate, 0, 0);
    if r >= 0 { r = swr_init(s); }
    if r < 0 { if s != 0 { swr_free(s); } return false; }
    d.swr = s; d.swr_rate = rate; d.swr_fmt = fmt;
    return true;
}

fn dec_audio(d: Dc&, pkt: u64) {
    if d.adec == 0 || !d.audio_mode { return; }
    if avcodec_send_packet(d.adec, pkt) < 0 && pkt != 0 { return; }
    while !d.has_cmd && avcodec_receive_frame(d.adec, d.fr) == 0 {
        if !ensure_swr(d) { av_frame_unref(d.fr); continue; }
        let fpts = rd_i64(d.fr + O_FR_PTS);
        let ns = rd_i32(d.fr + O_FR_NB_SAMPLES);
        var pts = 0.0;
        if fpts != AV_NOPTS { pts = fpts as f64 * d.atb - d.start; }
        else if d.a_next_valid { pts = d.a_next; }
        if d.a_next_valid && abs(pts - d.a_next) < 0.1 { pts = d.a_next; }       // 小さな揺れはならす
        var cap = swr_get_out_samples(d.swr, ns);
        if cap < 0 { cap = ns * 2 + 4096; }
        let need = cap as i64 * A_BPS;
        if need > d.ocap {
            if d.obuf != 0 { c_free(d.obuf); }
            d.obuf = c_malloc(need as u64);
            d.ocap = need;
            wr_u64(d.outp, d.obuf);
        }
        let n = swr_convert(d.swr, d.outp, cap, rd_u64(d.fr + O_FR_EXT_DATA), ns);
        av_frame_unref(d.fr);
        if n <= 0 { continue; }
        d.a_next = pts + n as f64 / A_RATE as f64;
        d.a_next_valid = true;
        var skip: i64 = 0;
        var cnt = n as i64;
        if pts + cnt as f64 / A_RATE as f64 <= d.discard_until { continue; }    // シーク先より前は捨てる
        if pts < d.discard_until {
            skip = ((d.discard_until - pts) * A_RATE as f64) as i64;
            if skip >= cnt { continue; }
            cnt -= skip;
            pts += skip as f64 / A_RATE as f64;
        }
        var ch = AChunk { gen: d.gen, kind: 0, pts: pts, n: cnt as i32, data: [] };
        ch.data.resize(cnt * 2, 0.0);
        peek_f32(ch.data[0], d.obuf + (skip * A_BPS) as u64, (cnt * A_BPS) as u64);
        if !put_audio(d, ch) { return; }
    }
}

fn dec_video(d: Dc&, pkt: u64) {
    if d.vdec == 0 { return; }
    if avcodec_send_packet(d.vdec, pkt) < 0 && pkt != 0 { return; }
    while !d.has_cmd && avcodec_receive_frame(d.vdec, d.fr) == 0 {
        let bet = rd_i64(d.fr + O_FR_BEST_EFFORT);
        let pts = if bet != AV_NOPTS { bet as f64 * d.vtb - d.start } else { d.vnext };
        d.vnext = pts + (if d.fps > 0.0 { 1.0 / d.fps } else { 0.04 });
        if pts < d.discard_until - 0.0005 { av_frame_unref(d.fr); continue; }
        let vf = av_frame_alloc();
        av_frame_move_ref(vf, d.fr);
        if !put_video(d, VFrame { gen: d.gen, pts: pts, f: vf }) { return; }
    }
}

// 字幕のパケットを 1 つ復号して、ASS の行をメインに送る
fn dec_sub(d: Dc&, si: i32, pkt: u64) {
    var j: i64 = -1;
    for i in d.n_sub as i64 { if d.sub_stream[i] == si { j = i; } }
    if j < 0 { return; }
    var got: i32 = 0;
    if avcodec_decode_subtitle2(d.sub_dec[j], d.sub, got, pkt) < 0 || got == 0 { return; }
    let pts = rd_i64(pkt + O_PK_PTS);
    if pts != AV_NOPTS {
        let t0 = (pts as f64 * d.sub_tb[j] * 1000.0 + 0.5) as i64 - (d.start * 1000.0 + 0.5) as i64;
        var dur = (rd_i64(pkt + O_PK_DURATION) as f64 * d.sub_tb[j] * 1000.0 + 0.5) as i64;
        if dur <= 0 { dur = rd_u32(d.sub + O_SUB_END_DISPLAY) as i64; }
        if dur <= 0 { dur = 4000; }
        let nr = rd_u32(d.sub + O_SUB_NUM_RECTS) as i64;
        let rects = rd_u64(d.sub + O_SUB_RECTS);
        for i in nr {
            let r = rd_u64(rects + (i * 8) as u64);
            if rd_i32(r + O_SR_TYPE) == SUBTITLE_ASS_I as i32 {
                var ev = SubEv { gen: d.gen, track: j as i32, t0: t0, dur: dur, text: [] };
                rd_cstr(rd_u64(r + O_SR_ASS), ev.text);
                if ev.text.len > 0 { if !put_sub(d, ev) { avsubtitle_free(d.sub); return; } }
            }
        }
    }
    avsubtitle_free(d.sub);
}

fn do_seek(d: Dc&, c: DCmd) {
    if c.a >= 0 && c.a < d.n_ast && c.a != d.ast_cur { open_audio_dec(d, c.a); }
    let ts = ((c.t + d.start) * AV_TIME_BASE_I as f64) as i64;
    if av_seek_frame(d.fmt, -1, ts, AVSEEK_BACKWARD as i32) < 0 {
        // シークできない入力。先頭に戻す試みだけして先へ進む
        av_seek_frame(d.fmt, -1, (d.start * AV_TIME_BASE_I as f64) as i64, AVSEEK_BACKWARD as i32);
    }
    if d.vdec != 0 { avcodec_flush_buffers(d.vdec); }
    if d.adec != 0 { avcodec_flush_buffers(d.adec); }
    for i in d.n_sub as i64 { avcodec_flush_buffers(d.sub_dec[i]); }
    d.a_next_valid = false;
    d.gen = c.gen;
    d.discard_until = c.t;
    d.vnext = c.t;
    d.eof = false;
}

fn take_cmds(d: Dc&) {
    loop {
        if !d.has_cmd { poll_cmd(d); }
        if !d.has_cmd { return; }
        d.has_cmd = false;
        if d.cmd.kind == 3 { d.quit = true; return; }
        if d.cmd.kind == 1 { do_seek(d, d.cmd); }
    }
}

thread_fn decoder() {
    let ini = qget<DInit>();
    var d = Dc {
        fmt: ini.fmt, vst: ini.vst, vdec: ini.vdec, vtb: ini.vtb, fps: ini.fps, start: ini.start,
        audio_mode: ini.audio_mode != 0, ast: ini.ast, n_ast: ini.n_ast, ast_cur: ini.ast_cur, adec: 0, atb: 1.0,
        swr: 0, swr_rate: 0, swr_fmt: 0, raw_layout: c_malloc(SZ_AVCHANNELLAYOUT), in_layout: c_malloc(SZ_AVCHANNELLAYOUT),
        out_layout: c_malloc(SZ_AVCHANNELLAYOUT),
        outp: c_malloc(8), obuf: 0, ocap: 0,
        a_next: 0.0, a_next_valid: false,
        n_sub: ini.n_sub, sub_stream: ini.sub_stream, sub_dec: ini.sub_dec, sub_tb: ini.sub_tb, sub: c_malloc(SZ_AVSUBTITLE),
        gen: ini.gen, discard_until: -1.0, vnext: 0.0,
        pk: av_packet_alloc(), fr: av_frame_alloc(),
        eof: false, quit: false, has_cmd: false, cmd: DCmd { kind: 0, gen: 0, a: 0, t: 0.0 },
    };
    c_memset(d.raw_layout, 0, SZ_AVCHANNELLAYOUT);
    c_memset(d.in_layout, 0, SZ_AVCHANNELLAYOUT);
    c_memset(d.out_layout, 0, SZ_AVCHANNELLAYOUT);
    c_memset(d.sub, 0, SZ_AVSUBTITLE);
    av_channel_layout_default(d.out_layout, 2);
    if d.audio_mode && d.n_ast > 0 { if !open_audio_dec(d, d.ast_cur) { d.audio_mode = false; } }

    loop {
        take_cmds(d);
        if d.quit { break; }
        if d.eof { sleep_ms(20); continue; }
        let r = av_read_frame(d.fmt, d.pk);
        if r < 0 {
            if r == AVERROR_EAGAIN as i32 { sleep_ms(2); continue; }
            dec_video(d, 0);
            dec_audio(d, 0);
            if !d.has_cmd {
                put_evt(d, DEvt { kind: 1, gen: d.gen });
                var endm = AChunk { gen: d.gen, kind: 1, pts: 0.0, n: 0, data: [] }; put_audio(d, endm);
                if !d.has_cmd { d.eof = true; }
            }
            continue;
        }
        let si = rd_i32(d.pk + O_PK_STREAM_INDEX);
        if si == d.vst { dec_video(d, d.pk); }
        else if d.audio_mode && d.n_ast > 0 && si == d.ast[d.ast_cur as i64] { dec_audio(d, d.pk); }
        else { dec_sub(d, si, d.pk); }
        av_packet_unref(d.pk);
    }
    if d.adec != 0 { avcodec_free_context(d.adec); }
    if d.swr != 0 { swr_free(d.swr); }
    av_channel_layout_uninit(d.raw_layout); av_channel_layout_uninit(d.in_layout); av_channel_layout_uninit(d.out_layout);
    c_free(d.raw_layout); c_free(d.in_layout); c_free(d.out_layout); c_free(d.outp); c_free(d.sub);
    if d.obuf != 0 { c_free(d.obuf); }
    av_packet_free(d.pk);
    av_frame_free(d.fr);
}

// ================================================================== メイン側の状態

struct Label { s: u8[..200] }

struct MS {
    is_open: bool,
    gen: i32 = 0, next_gen: i32 = 1,
    fmt: u64 = 0, start: f64 = 0.0, duration: f64 = 0.0,
    vst: i32 = -1, vw: i32 = 0, vh: i32 = 0, fps: f64 = 0.0, vdec: u64 = 0, vtb: f64 = 1.0,
    sws: u64 = 0, sws_cs: i32 = -1, sws_range: i32 = -1,
    n_ast: i32 = 0, ast: i32[16] = [0; 16], ast_cur: i32 = 0,
    audio_mode: bool = false, pa: u64 = 0,
    n_sub: i32 = 0, n_sub_embedded: i32 = 0,
    sub_trk: u64[32] = [0; 32], sub_dec: u64[32] = [0; 32], sub_tb: f64[32] = [0.0; 32], sub_stream: i32[32] = [-1; 32],
    sub_label: Label[32] = [Label { s: [] }; 32],
    sub_sel: i32 = -1, sub_last_sel: i32 = -2, sub_last_w: i32 = 0, sub_last_h: i32 = 0,
    al: u64 = 0, ar: u64 = 0,
    cover: u64 = 0, cover_w: i32 = 0, cover_h: i32 = 0,
    vq_f: u64[64] = [0; 64], vq_pts: f64[64] = [0.0; 64], vq_head: i64 = 0, vq_count: i64 = 0,
    cur: u64 = 0, cur_pts: f64 = 0.0,
    paused: bool = true, ended: bool = false, seeking: bool = false, eof: bool = false, a_eof: bool = false,
    a_wall: bool = false, want_first: bool = true,
    seek_target: f64 = 0.0, anchor_media: f64 = 0.0, anchor_time: f64 = 0.0, last_vpts: f64 = 0.0, a_end_pts: f64 = 0.0,
    clk_valid: bool = false, clk_pts: f64 = 0.0, clk_t: f64 = 0.0, clk_rx: f64 = 0.0, serial: i32 = 0,
    a_switch: i32 = -1,
    volume: f32 = 1.0,
    dec_id: i64 = -1, aud_id: i64 = -1,
    scratch: u64 = 0, ssub: u64 = 0,
    err: u8[..256] = [],
}

var M = MS { is_open: false };

fn set_err(msg: const u8[:]) {
    M.err.clear();
    M.err.append(msg);
}

fn sm_error(dst: u8[:]) -> i64 {
    return put_str(dst, M.err[..]);
}

fn drain_queues() {
    loop { let v, ok = qpoll<VFrame>(); if !ok { break; } var f = v.f; av_frame_free(f); }
    loop { let a, ok = qpoll<AChunk>(); if !ok { break; } }
    loop { let a, ok = qpoll<AClk>(); if !ok { break; } }
    loop { let a, ok = qpoll<SubEv>(); if !ok { break; } }
    loop { let a, ok = qpoll<DEvt>(); if !ok { break; } }
    loop { let a, ok = qpoll<DCmd>(); if !ok { break; } }
    loop { let a, ok = qpoll<ACmd>(); if !ok { break; } }
    loop { let a, ok = qpoll<DInit>(); if !ok { break; } }
}

// ------------------------------------------------------------------ 時計

fn clock_calc() -> f64 {
    var c = 0.0;
    let now = clock();
    if M.seeking {
        c = M.seek_target;
    } else if M.audio_mode && !M.a_wall && M.clk_valid {
        c = if M.paused { M.anchor_media } else { M.clk_pts + (now - M.clk_t) };
        // 見張り: 音の知らせがずっと来ない(出力の機器が動かない、Bluetooth が切れた、など)なら、音をあきらめて壁時計に移る。
        // 映像が止まったままにならないように
        if !M.paused && now - M.clk_rx > 2.0 {
            M.audio_mode = false; M.a_wall = true;
            M.anchor_media = c; M.anchor_time = now;
        }
    } else {
        c = if M.paused { M.anchor_media } else { M.anchor_media + (now - M.anchor_time) };
    }
    if M.duration > 0.0 && c > M.duration { c = M.duration; }
    return if c < 0.0 { 0.0 } else { c };
}

fn pump_audio_clock() {
    let now = clock();
    loop {
        let c, ok = qpoll<AClk>();
        if !ok { break; }
        if c.gen != M.gen || c.serial != M.serial { continue; }
        M.seeking = false;
        if c.eof != 0 {
            // 音が先に終わった: 以後は壁時計
            M.a_eof = true;
            if !M.a_wall { M.a_wall = true; M.anchor_media = c.end_pts; M.anchor_time = now; }
            continue;
        }
        M.clk_pts = c.media_pts; M.clk_t = c.t; M.clk_rx = now; M.clk_valid = true;
        M.a_end_pts = c.end_pts;
    }
}

fn sm_clock(h: i64) -> f64 {
    pump_audio_clock();
    return clock_calc();
}

// ------------------------------------------------------------------ 字幕

fn label_of(st: u64, out: u8[>..]&) {
    let kl = "language\0";
    let kt = "title\0";
    let md = rd_u64(st + O_ST_METADATA);
    let l = av_dict_get(md, kl[0], 0, 0);
    let t = av_dict_get(md, kt[0], 0, 0);
    if l != 0 { rd_cstr(rd_u64(l + O_DE_VALUE), out); out.push(' '); }
    if t != 0 { rd_cstr(rd_u64(t + O_DE_VALUE), out); out.push(' '); }
    out.push('(');
    rd_cstr(avcodec_get_name(rd_i32(rd_u64(st + O_ST_CODECPAR) + O_CP_CODEC_ID)), out);
    out.push(')');
}

fn is_text_sub(par: u64) -> bool {
    let de = avcodec_descriptor_get(rd_i32(par + O_CP_CODEC_ID));
    return de != 0 && (rd_i32(de + O_CD_PROPS) & AV_PROP_TEXT_SUB as i32) != 0;
}

fn stream_of(fmt: u64, i: i64) -> u64 {
    return rd_u64(rd_u64(fmt + O_FMT_STREAMS) + (i * 8) as u64);
}

// 字幕のストリームを開いて、libass のトラックを作る。成功で true (dec と trk に入る)
fn sub_open_stream(st: u64, dec: u64&, trk: u64&) -> bool {
    let par = rd_u64(st + O_ST_CODECPAR);
    let codec = avcodec_find_decoder(rd_i32(par + O_CP_CODEC_ID));
    if codec == 0 { return false; }
    var ctx = avcodec_alloc_context3(codec);
    if ctx == 0 { return false; }
    avcodec_parameters_to_context(ctx, par);
    wr_i32(ctx + O_CTX_PKT_TIMEBASE, rd_i32(st + O_ST_TIME_BASE));
    wr_i32(ctx + O_CTX_PKT_TIMEBASE + 4, rd_i32(st + O_ST_TIME_BASE + 4));
    if avcodec_open2(ctx, codec, 0) < 0 { avcodec_free_context(ctx); return false; }
    let t = ass_new_track(M.al);
    if t == 0 { avcodec_free_context(ctx); return false; }
    let hdr = rd_u64(ctx + O_CTX_SUB_HEADER);
    let hsz = rd_i32(ctx + O_CTX_SUB_HEADER_SIZE);
    if hdr != 0 && hsz > 0 { ass_process_codec_private(t, hdr, hsz); }
    dec = ctx; trk = t;
    return true;
}

fn sm_sub_count(h: i64) -> i32 { return M.n_sub; }

fn sm_sub_select(h: i64, idx: i32) {
    M.sub_sel = if idx >= 0 && idx < M.n_sub { idx } else { -1 };
}

// 外部の字幕ファイル(srt / ass / vtt など)を全部読み込んで、トラックとして足す。足した番号(失敗は -1)
fn sm_sub_load(h: i64, path: const u8[:]) -> i32 {
    if M.al == 0 || M.ar == 0 || M.n_sub >= MAX_SUBS as i32 { return -1; }
    var fc: u64 = 0;
    if avformat_open_input(fc, path[0], 0, 0) < 0 { return -1; }
    var idx: i32 = -1;
    if avformat_find_stream_info(fc, 0) >= 0 {
        let ns = rd_u32(fc + O_FMT_NB_STREAMS) as i64;
        for i in ns {
            if idx >= 0 { break; }
            let st = stream_of(fc, i);
            let par = rd_u64(st + O_ST_CODECPAR);
            if rd_i32(par + O_CP_CODEC_TYPE) != AVMEDIA_SUBTITLE as i32 || !is_text_sub(par) { continue; }
            var dec: u64 = 0;
            var trk: u64 = 0;
            if !sub_open_stream(st, dec, trk) { break; }
            let tb = rd_i32(st + O_ST_TIME_BASE) as f64 / rd_i32(st + O_ST_TIME_BASE + 4) as f64;
            let pk = av_packet_alloc();
            while av_read_frame(fc, pk) >= 0 {
                if rd_i32(pk + O_PK_STREAM_INDEX) == i as i32 {
                    var got: i32 = 0;
                    if avcodec_decode_subtitle2(dec, M.ssub, got, pk) >= 0 && got != 0 {
                        let pts = rd_i64(pk + O_PK_PTS);
                        if pts != AV_NOPTS {
                            let t0 = (pts as f64 * tb * 1000.0 + 0.5) as i64;
                            var dur = (rd_i64(pk + O_PK_DURATION) as f64 * tb * 1000.0 + 0.5) as i64;
                            if dur <= 0 { dur = rd_u32(M.ssub + O_SUB_END_DISPLAY) as i64; }
                            if dur <= 0 { dur = 4000; }
                            let nr = rd_u32(M.ssub + O_SUB_NUM_RECTS) as i64;
                            let rects = rd_u64(M.ssub + O_SUB_RECTS);
                            for k in nr {
                                let r = rd_u64(rects + (k * 8) as u64);
                                let a = rd_u64(r + O_SR_ASS);
                                if rd_i32(r + O_SR_TYPE) == SUBTITLE_ASS_I as i32 && a != 0 {
                                    ass_process_chunk(trk, a, c_strlen(a) as i32, t0, dur);
                                }
                            }
                        }
                        avsubtitle_free(M.ssub);
                    }
                }
                av_packet_unref(pk);
            }
            var pkf = pk;
            av_packet_free(pkf);
            // 名前は、ファイルの名前
            var base = path.len;
            if base > 0 { base -= 1; }                      // 終わりの NUL
            var s = base;
            while s > 0 && path[s - 1] != '/' { s--; }
            M.sub_label[M.n_sub as i64].s.clear();
            M.sub_label[M.n_sub as i64].s.append(path[s..base]);
            avcodec_free_context(dec);                     // 字幕は読み切ったので、復号器はいらない
            M.sub_trk[M.n_sub as i64] = trk;
            M.sub_dec[M.n_sub as i64] = 0;
            M.sub_stream[M.n_sub as i64] = -1;
            idx = M.n_sub;
            M.n_sub += 1;
        }
    }
    avformat_close_input(fc);
    return idx;
}

// 字幕を w × hh の透明な RGBA(非乗算アルファ)に描く。時刻 t は秒。
// 戻り値: 1 = dst を書き換えた, 0 = 前と同じ(dst はそのまま), -1 = 置き場が小さい
fn sm_sub_render(h: i64, w: i32, hh: i32, t: f64, dst: u8[:]) -> i32 {
    if w <= 0 || hh <= 0 || dst.len < w as i64 * hh as i64 * 4 { return -1; }
    let force = M.sub_last_sel != M.sub_sel || M.sub_last_w != w || M.sub_last_h != hh;
    M.sub_last_sel = M.sub_sel; M.sub_last_w = w; M.sub_last_h = hh;
    let total = w as i64 * hh as i64 * 4;
    if M.sub_sel < 0 || M.ar == 0 {
        if !force { return 0; }
        for i in total { dst[i] = 0; }
        return 1;
    }
    ass_set_frame_size(M.ar, w, hh);
    ass_set_storage_size(M.ar, if M.vw > 0 { M.vw } else { w }, if M.vh > 0 { M.vh } else { hh });
    var change: i32 = 0;
    var img = ass_render_frame(M.ar, M.sub_trk[M.sub_sel as i64], (t * 1000.0 + 0.5) as i64, change);
    if !force && change == 0 { return 0; }
    for i in total { dst[i] = 0; }
    var row: u8[>..] = [];
    while img != 0 {
        let iw = rd_i32(img + O_ASSI_W) as i64;
        let ih = rd_i32(img + O_ASSI_H) as i64;
        let stride = rd_i32(img + O_ASSI_STRIDE) as i64;
        let bmp = rd_u64(img + O_ASSI_BITMAP);
        let col = rd_u32(img + O_ASSI_COLOR) as i64;
        let dx0 = rd_i32(img + O_ASSI_DST_X) as i64;
        let dy0 = rd_i32(img + O_ASSI_DST_Y) as i64;
        let cr = (col >> 24) & 255;
        let cg = (col >> 16) & 255;
        let cb = (col >> 8) & 255;
        let ca = 255 - (col & 255);
        row.resize(iw, 0);
        for y in ih {
            let dy = dy0 + y;
            if dy < 0 || dy >= hh as i64 { continue; }
            peek_u8(row[0], bmp + (y * stride) as u64, iw as u64);
            for x in iw {
                let dx = dx0 + x;
                if dx < 0 || dx >= w as i64 { continue; }
                let sa = row[x] as i64 * ca / 255;
                if sa == 0 { continue; }
                let o = (dy * w as i64 + dx) * 4;
                let da = dst[o + 3] as i64;
                let oa = sa + da * (255 - sa) / 255;
                let dw = da * (255 - sa) / 255;
                dst[o] = ((cr * sa + dst[o] as i64 * dw) / oa) as u8;
                dst[o + 1] = ((cg * sa + dst[o + 1] as i64 * dw) / oa) as u8;
                dst[o + 2] = ((cb * sa + dst[o + 2] as i64 * dw) / oa) as u8;
                dst[o + 3] = oa as u8;
            }
        }
        img = rd_u64(img + O_ASSI_NEXT);
    }
    return 1;
}

// ------------------------------------------------------------------ 映像の変換

fn to_rgba(sws: u64&, cs_cache: i32&, rg_cache: i32&, f: u64, dw: i32, dh: i32, dst: u8[:]) -> bool {
    let w = rd_i32(f + O_FR_WIDTH);
    let hgt = rd_i32(f + O_FR_HEIGHT);
    let old = sws;
    sws = sws_getCachedContext(old, w, hgt, rd_i32(f + O_FR_FORMAT), dw, dh, AV_PIX_FMT_RGBA_I as i32, SWS_BILINEAR_I as i32, 0, 0, 0);
    if sws == 0 { return false; }
    let space = rd_i32(f + O_FR_COLORSPACE);
    var cs: i32 = 0;
    if space == AVCOL_SPC_BT709_I as i32 { cs = SWS_CS_ITU709_I as i32; }
    else if space == AVCOL_SPC_BT470BG_I as i32 || space == AVCOL_SPC_SMPTE170M_I as i32 { cs = SWS_CS_ITU601_I as i32; }
    else if space == AVCOL_SPC_BT2020_NCL_I as i32 || space == AVCOL_SPC_BT2020_CL_I as i32 { cs = SWS_CS_BT2020_I as i32; }
    else { cs = if hgt >= 720 { SWS_CS_ITU709_I as i32 } else { SWS_CS_ITU601_I as i32 }; }
    let rg: i32 = if rd_i32(f + O_FR_COLOR_RANGE) == AVCOL_RANGE_JPEG_I as i32 { 1 } else { 0 };
    if sws != old || cs != cs_cache || rg != rg_cache {
        sws_setColorspaceDetails(sws, sws_getCoefficients(cs), rg, sws_getCoefficients(SWS_CS_DEFAULT_I as i32), 1, 0, 65536, 65536);
        cs_cache = cs; rg_cache = rg;
    }
    // dst の置き場: ポインタ 4 つと、行の長さ 4 つ
    c_memset(M.scratch, 0, 48);
    wr_u64(M.scratch, addr_u8(dst[0], dst[0], 0));
    wr_i32(M.scratch + 32, dw * 4);
    sws_scale(sws, f + O_FR_DATA, f + O_FR_LINESIZE, 0, hgt, M.scratch, M.scratch + 32);
    return true;
}

fn load_cover(st: u64) {
    let par = rd_u64(st + O_ST_CODECPAR);
    let codec = avcodec_find_decoder(rd_i32(par + O_CP_CODEC_ID));
    let pic = st + O_ST_ATTACHED_PIC;
    if codec == 0 || rd_i32(pic + O_PK_SIZE) <= 0 { return; }
    var ctx = avcodec_alloc_context3(codec);
    avcodec_parameters_to_context(ctx, par);
    var fr = av_frame_alloc();
    if avcodec_open2(ctx, codec, 0) >= 0 && avcodec_send_packet(ctx, pic) >= 0 {
        avcodec_send_packet(ctx, 0);
        if avcodec_receive_frame(ctx, fr) == 0 {
            let w = rd_i32(fr + O_FR_WIDTH);
            let hgt = rd_i32(fr + O_FR_HEIGHT);
            if w > 0 && hgt > 0 {
                var buf: u8[>..] = [];
                buf.resize(w as i64 * hgt as i64 * 4, 0);
                var sws: u64 = 0;
                var cs: i32 = -1;
                var rg: i32 = -1;
                if to_rgba(sws, cs, rg, fr, w, hgt, buf[..]) {
                    M.cover = c_malloc(buf.len as u64);
                    poke_u8(M.cover, buf[0], buf.len as u64);
                    M.cover_w = w; M.cover_h = hgt;
                }
                if sws != 0 { sws_freeContext(sws); }
            }
        }
    }
    av_frame_free(fr);
    avcodec_free_context(ctx);
}

// ------------------------------------------------------------------ 開く・閉じる

fn close_all() {
    if M.dec_id >= 0 {
        qput(DCmd { kind: 3, gen: 0, a: 0, t: 0.0 });
        thread_wait(M.dec_id);
        M.dec_id = -1;
    }
    if M.aud_id >= 0 {
        qput(ACmd { kind: 5, gen: 0, serial: 0, v: 0.0 });
        thread_wait(M.aud_id);
        M.aud_id = -1;
    }
    drain_queues();
    if M.pa != 0 { pa_simple_free(M.pa); M.pa = 0; }
    while M.vq_count > 0 {
        var f = M.vq_f[M.vq_head];
        av_frame_free(f);
        M.vq_head = (M.vq_head + 1) % 64; M.vq_count--;
    }
    if M.cur != 0 { var f = M.cur; av_frame_free(f); M.cur = 0; }
    if M.sws != 0 { sws_freeContext(M.sws); M.sws = 0; }
    if M.vdec != 0 { var c = M.vdec; avcodec_free_context(c); M.vdec = 0; }
    for i in M.n_sub as i64 {
        if M.sub_dec[i] != 0 { var c = M.sub_dec[i]; avcodec_free_context(c); M.sub_dec[i] = 0; }
        if M.sub_trk[i] != 0 { ass_free_track(M.sub_trk[i]); M.sub_trk[i] = 0; }
    }
    if M.ar != 0 { ass_renderer_done(M.ar); M.ar = 0; }
    if M.al != 0 { ass_library_done(M.al); M.al = 0; }
    if M.cover != 0 { c_free(M.cover); M.cover = 0; }
    if M.scratch != 0 { c_free(M.scratch); M.scratch = 0; }
    if M.ssub != 0 { c_free(M.ssub); M.ssub = 0; }
    if M.fmt != 0 { var f = M.fmt; avformat_close_input(f); M.fmt = 0; }
    M.is_open = false;
}

// 開く。成功でハンドル(0 以外)、失敗で 0(理由は sm_error)。path は、終わりが NUL の文字列。
// info は 16 個の i64:
//   0 映像あり 1 幅 2 高さ 3 fps×1000 4 音声あり 5 音声トラック数 6 字幕トラック数
//   7 長さ(ms) 8 表紙あり 9 表紙の幅 10 表紙の高さ 11 いまの音声トラック 12 いまの字幕(-1=なし)
//   13 音を実際に出せる
fn sm_open(path: const u8[:], info: i64[:]) -> i64 {
    let ng = M.next_gen;
    M = MS { is_open: true };
    M.next_gen = ng + 1;
    M.gen = ng;
    drain_queues();
    av_log_set_level(16);
    qlimit<VFrame>(4);
    qlimit<AChunk>(300);
    qlimit<AClk>(512);
    qlimit<SubEv>(4000);
    qlimit<DEvt>(8);
    M.scratch = c_malloc(64);
    M.ssub = c_malloc(SZ_AVSUBTITLE);
    c_memset(M.ssub, 0, SZ_AVSUBTITLE);

    var fmt: u64 = 0;
    let r = avformat_open_input(fmt, path[0], 0, 0);
    if r < 0 {
        var b: u8[>..] = [];
        b.resize(128, 0);
        av_strerror(r, b[0], 128);
        var m: u8[>..] = [];
        m.append("開けません: ");
        rd_cstr(addr_u8(b[0], b[0], 0), m);
        set_err(m[..]);
        close_all();
        return 0;
    }
    M.fmt = fmt;
    if avformat_find_stream_info(fmt, 0) < 0 { set_err("中身を読めません"); close_all(); return 0; }
    let st0 = rd_i64(fmt + O_FMT_START_TIME);
    let du = rd_i64(fmt + O_FMT_DURATION);
    M.start = if st0 != AV_NOPTS { st0 as f64 / AV_TIME_BASE_I as f64 } else { 0.0 };
    M.duration = if du > 0 { du as f64 / AV_TIME_BASE_I as f64 } else { 0.0 };
    let ns = rd_u32(fmt + O_FMT_NB_STREAMS) as i64;
    for i in ns { wr_i32(stream_of(fmt, i) + O_ST_DISCARD, AVDISCARD_ALL_I as i32); }

    // 映像(表紙の画像だけのものは、映像ではなく表紙として扱う)
    for i in ns {
        let st = stream_of(fmt, i);
        let par = rd_u64(st + O_ST_CODECPAR);
        if rd_i32(par + O_CP_CODEC_TYPE) != AVMEDIA_VIDEO as i32 { continue; }
        if (rd_i32(st + O_ST_DISPOSITION) & AV_DISP_ATTACHED_PIC as i32) != 0 { if M.cover == 0 { load_cover(st); } continue; }
        if M.vst >= 0 { continue; }
        let codec = avcodec_find_decoder(rd_i32(par + O_CP_CODEC_ID));
        if codec == 0 { continue; }
        var ctx = avcodec_alloc_context3(codec);
        avcodec_parameters_to_context(ctx, par);
        wr_i32(ctx + O_CTX_PKT_TIMEBASE, rd_i32(st + O_ST_TIME_BASE));
        wr_i32(ctx + O_CTX_PKT_TIMEBASE + 4, rd_i32(st + O_ST_TIME_BASE + 4));
        wr_i32(ctx + O_CTX_THREAD_COUNT, 0);
        if avcodec_open2(ctx, codec, 0) < 0 { avcodec_free_context(ctx); continue; }
        M.vst = i as i32; M.vdec = ctx;
        M.vtb = rd_i32(st + O_ST_TIME_BASE) as f64 / rd_i32(st + O_ST_TIME_BASE + 4) as f64;
        M.vw = rd_i32(ctx + O_CTX_WIDTH); M.vh = rd_i32(ctx + O_CTX_HEIGHT);
        let fr = av_guess_frame_rate(fmt, st, 0);
        M.fps = if fr.num > 0 && fr.den > 0 { fr.num as f64 / fr.den as f64 } else { 0.0 };
        wr_i32(st + O_ST_DISCARD, AVDISCARD_NONE_I as i32);
    }
    if M.vst >= 0 && (M.vw <= 0 || M.vh <= 0) { set_err("映像の大きさが分かりません"); close_all(); return 0; }

    // 音声
    let best_a = av_find_best_stream(fmt, AVMEDIA_AUDIO as i32, -1, -1, 0, 0);
    for i in ns {
        if M.n_ast >= MAX_AST as i32 { break; }
        let st = stream_of(fmt, i);
        let par = rd_u64(st + O_ST_CODECPAR);
        if rd_i32(par + O_CP_CODEC_TYPE) != AVMEDIA_AUDIO as i32 || avcodec_find_decoder(rd_i32(par + O_CP_CODEC_ID)) == 0 { continue; }
        if i as i32 == best_a { M.ast_cur = M.n_ast; }
        M.ast[M.n_ast as i64] = i as i32;
        M.n_ast += 1;
    }
    if M.n_ast > 0 {
        let name = "指物プレーヤー\0";
        let sname = "playback\0";
        let spec = PaSpec { format: 5, rate: A_RATE as u32, channels: 2 };
        let attr = PaAttr { maxlength: 4294967295, tlength: 76800, prebuf: 4294967295, minreq: 4294967295, fragsize: 4294967295 };
        var perr: i32 = 0;
        M.pa = pa_simple_new(0, name[0], 1, 0, sname[0], spec, 0, attr, perr);
        M.audio_mode = M.pa != 0;
    }
    if M.vst < 0 && !M.audio_mode && M.cover == 0 {
        set_err(if M.n_ast > 0 { "音の出力を開けません" } else { "再生できる映像も音もありません" });
        close_all(); return 0;
    }

    // 字幕(文字のものだけ)
    M.al = ass_library_init();
    if M.al != 0 {
        for i in ns {                       // 添付フォント(mkv など)
            let st = stream_of(fmt, i);
            let par = rd_u64(st + O_ST_CODECPAR);
            if rd_i32(par + O_CP_CODEC_TYPE) != AVMEDIA_ATTACHMENT as i32 || rd_i32(par + O_CP_EXTRADATA_SIZE) <= 0 { continue; }
            let kf = "filename\0";
            let fe = av_dict_get(rd_u64(st + O_ST_METADATA), kf[0], 0, 0);
            var nm: u8[>..] = [];
            if fe != 0 { rd_cstr(rd_u64(fe + O_DE_VALUE), nm); } else { nm.append("attached"); }
            nm.push(0);
            ass_add_font(M.al, nm[0], rd_u64(par + O_CP_EXTRADATA), rd_i32(par + O_CP_EXTRADATA_SIZE) as u64);
        }
        M.ar = ass_renderer_init(M.al);
        if M.ar != 0 {
            let fam = "sans-serif\0";
            ass_set_fonts(M.ar, 0, fam[0], ASS_FONTPROVIDER_AUTODETECT_I as i32, 0, 1);
        }
        for i in ns {
            if M.n_sub >= MAX_SUBS as i32 || M.ar == 0 { break; }
            let st = stream_of(fmt, i);
            let par = rd_u64(st + O_ST_CODECPAR);
            if rd_i32(par + O_CP_CODEC_TYPE) != AVMEDIA_SUBTITLE as i32 || !is_text_sub(par) { continue; }
            var dec: u64 = 0;
            var trk: u64 = 0;
            if !sub_open_stream(st, dec, trk) { continue; }
            let j = M.n_sub as i64;
            M.sub_dec[j] = dec; M.sub_trk[j] = trk;
            M.sub_tb[j] = rd_i32(st + O_ST_TIME_BASE) as f64 / rd_i32(st + O_ST_TIME_BASE + 4) as f64;
            M.sub_stream[j] = i as i32;
            M.sub_label[j].s.clear();
            var lb: u8[>..] = [];
            label_of(st, lb);
            M.sub_label[j].s.append(lb[..(if lb.len > 200 { 200 } else { lb.len })]);
            wr_i32(st + O_ST_DISCARD, AVDISCARD_NONE_I as i32);
            M.n_sub += 1;
        }
        M.n_sub_embedded = M.n_sub;
    }

    for i in 16 { info[i] = 0; }
    info[0] = if M.vst >= 0 { 1 } else { 0 }; info[1] = M.vw as i64; info[2] = M.vh as i64;
    info[3] = (M.fps * 1000.0 + 0.5) as i64;
    info[4] = if M.n_ast > 0 { 1 } else { 0 }; info[5] = M.n_ast as i64; info[6] = M.n_sub as i64;
    info[7] = (M.duration * 1000.0 + 0.5) as i64;
    info[8] = if M.cover != 0 { 1 } else { 0 }; info[9] = M.cover_w as i64; info[10] = M.cover_h as i64;
    info[11] = M.ast_cur as i64; info[12] = M.sub_sel as i64; info[13] = if M.audio_mode { 1 } else { 0 };
    M.anchor_media = 0.0; M.anchor_time = clock();

    // 作業を始める
    var di = DInit {
        fmt: fmt, vst: M.vst, vdec: M.vdec, vtb: M.vtb, fps: M.fps, start: M.start,
        audio_mode: if M.audio_mode { 1 } else { 0 }, ast_cur: M.ast_cur, n_ast: M.n_ast, ast: M.ast,
        n_sub: M.n_sub_embedded, sub_stream: M.sub_stream, sub_dec: M.sub_dec, sub_tb: M.sub_tb,
        gen: M.gen,
    };
    qput(di);
    M.dec_id = thread_spawn(decoder);
    if M.audio_mode {
        qput(ACmd { kind: 3, gen: M.gen, serial: 0, v: 0.0 });
        M.aud_id = thread_spawn(audio_worker, M.pa);
    }
    return 1;
}

fn sm_close(h: i64) {
    if M.is_open { close_all(); }
}

// ------------------------------------------------------------------ 操作

fn clear_vq() {
    while M.vq_count > 0 {
        var f = M.vq_f[M.vq_head];
        av_frame_free(f);
        M.vq_head = (M.vq_head + 1) % 64; M.vq_count--;
    }
    M.vq_head = 0;
}

fn sm_seek(h: i64, t0: f64) {
    var t = t0;
    if t < 0.0 { t = 0.0; }
    if M.duration > 0.0 && t > M.duration { t = M.duration; }
    M.gen = M.next_gen; M.next_gen += 1;
    M.seek_target = t;
    clear_vq();
    M.want_first = true; M.seeking = true; M.eof = false; M.a_eof = false; M.a_wall = false; M.ended = false;
    M.clk_valid = false;
    M.a_end_pts = t; M.anchor_media = t; M.anchor_time = clock();
    for i in M.n_sub_embedded as i64 { ass_flush_events(M.sub_trk[i]); }
    qput(DCmd { kind: 1, gen: M.gen, a: M.a_switch, t: t });
    M.a_switch = -1;
    if M.audio_mode { qput(ACmd { kind: 3, gen: M.gen, serial: M.serial, v: 0.0 }); }
}

fn sm_pause(h: i64) {
    if !M.paused {
        pump_audio_clock();
        M.anchor_media = clock_calc();
        M.paused = true;
        if M.audio_mode { qput(ACmd { kind: 1, gen: M.gen, serial: M.serial, v: 0.0 }); }
    }
}

fn sm_play(h: i64) {
    if M.ended { sm_seek(h, 0.0); }
    if M.paused {
        M.anchor_time = clock();
        M.paused = false;
        M.serial += 1;
        M.clk_valid = false;
        if M.audio_mode { qput(ACmd { kind: 2, gen: M.gen, serial: M.serial, v: 0.0 }); }
    }
}

fn sm_set_volume(h: i64, v0: f64) {
    var v = v0;
    if v < 0.0 { v = 0.0; }
    if v > 2.0 { v = 2.0; }
    M.volume = v as f32;
    if M.audio_mode { qput(ACmd { kind: 4, gen: M.gen, serial: M.serial, v: v }); }
}

fn sm_duration(h: i64) -> f64 { return M.duration; }

// 0 = 再生中, 1 = 一時停止, 2 = 最後まで来た
fn sm_state(h: i64) -> i32 {
    return if M.ended { 2 } else if M.paused { 1 } else { 0 };
}

// 音声トラックの切り替え(いまの位置から)
fn sm_select_audio(h: i64, idx: i32) {
    if idx < 0 || idx >= M.n_ast || !M.audio_mode || idx == M.ast_cur { return; }
    pump_audio_clock();
    let c = clock_calc();
    M.a_switch = idx;
    M.ast_cur = idx;
    sm_seek(h, c);
}

// 新しく見せるフレームがあれば 1(そのあと sm_frame_copy)。最後まで来たら state が 2 になる
fn sm_tick(h: i64) -> i32 {
    pump_audio_clock();
    // 字幕(ASS の行)
    loop {
        var ev, ok = qpoll<SubEv>();
        if !ok { break; }
        if ev.gen != M.gen || ev.track < 0 || ev.track >= M.n_sub { continue; }
        ass_process_chunk(M.sub_trk[ev.track as i64], addr_u8(ev.text[0], ev.text[0], 0), ev.text.len as i32, ev.t0, ev.dur);
    }
    // 読み込みの終わり
    loop {
        let e, ok = qpoll<DEvt>();
        if !ok { break; }
        if e.gen == M.gen && e.kind == 1 { M.eof = true; M.seeking = false; }
    }
    // 映像
    while M.vq_count < VQ_CAP {
        let v, ok = qpoll<VFrame>();
        if !ok { break; }
        if v.gen != M.gen { var f = v.f; av_frame_free(f); continue; }
        let slot = (M.vq_head + M.vq_count) % 64;
        M.vq_f[slot] = v.f; M.vq_pts[slot] = v.pts;
        M.vq_count++;
        M.last_vpts = v.pts;
        if M.seeking && !M.audio_mode {
            M.seeking = false; M.anchor_media = M.seek_target; M.anchor_time = clock();
        }
    }
    var got: i32 = 0;
    let t = clock_calc();
    while M.vq_count > 0 {
        if !(M.want_first || M.vq_pts[M.vq_head] <= t + 0.002) { break; }
        if M.cur != 0 { var f = M.cur; av_frame_free(f); }
        M.cur = M.vq_f[M.vq_head]; M.cur_pts = M.vq_pts[M.vq_head];
        M.vq_head = (M.vq_head + 1) % 64; M.vq_count--;
        M.want_first = false; got = 1;
    }
    if !M.ended && M.eof && M.vq_count == 0 && !M.seeking {
        var end_t = M.last_vpts;
        if M.audio_mode && M.a_end_pts > end_t { end_t = M.a_end_pts; }
        if M.duration > 0.0 && end_t > M.duration { end_t = M.duration; }
        if t >= end_t - 0.03 {
            M.ended = true;
            if !M.paused {
                M.anchor_media = t; M.paused = true;
                if M.audio_mode { qput(ACmd { kind: 1, gen: M.gen, serial: M.serial, v: 0.0 }); }
            }
        }
    }
    return got;
}

fn sm_frame_pts(h: i64) -> f64 { return M.cur_pts; }

// いまのフレームを RGBA(映像の大きさ w * h * 4 バイト)にして dst に書く。1 = 書いた, 0 = まだ無い, -1 = 置き場が小さい
fn sm_frame_copy(h: i64, dst: u8[:]) -> i32 {
    if M.cur == 0 { return 0; }
    if dst.len < M.vw as i64 * M.vh as i64 * 4 { return -1; }
    return if to_rgba(M.sws, M.sws_cs, M.sws_range, M.cur, M.vw, M.vh, dst) { 1 } else { 0 };
}

fn sm_cover_copy(h: i64, dst: u8[:]) -> i32 {
    if M.cover == 0 { return 0; }
    let n = M.cover_w as i64 * M.cover_h as i64 * 4;
    if dst.len < n { return -1; }
    peek_u8(dst[0], M.cover, n as u64);
    return 1;
}

// ------------------------------------------------------------------ 文字の情報

// kind: 0 = タイトル 1 = アーティスト 2 = アルバム
fn sm_meta(h: i64, kind: i32, dst: u8[:]) -> i64 {
    if kind < 0 || kind > 2 { return 0; }
    var key: u8[>..] = [];
    key.append(if kind == 0 { "title" } else if kind == 1 { "artist" } else { "album" });
    key.push(0);
    var e = av_dict_get(rd_u64(M.fmt + O_FMT_METADATA), key[0], 0, 0);
    if e == 0 && kind == 1 {
        let k2 = "album_artist\0";
        e = av_dict_get(rd_u64(M.fmt + O_FMT_METADATA), k2[0], 0, 0);
    }
    let ns = rd_u32(M.fmt + O_FMT_NB_STREAMS) as i64;
    for i in ns {
        if e == 0 { e = av_dict_get(rd_u64(stream_of(M.fmt, i) + O_ST_METADATA), key[0], 0, 0); }
    }
    var out: u8[>..] = [];
    if e != 0 { rd_cstr(rd_u64(e + O_DE_VALUE), out); }
    return put_str(dst, out[..]);
}

// kind: 1 = 音声 2 = 字幕。ラベルは「言語 タイトル (コーデック)」
fn sm_track_label(h: i64, kind: i32, idx: i32, dst: u8[:]) -> i64 {
    var out: u8[>..] = [];
    if kind == 1 && idx >= 0 && idx < M.n_ast { label_of(stream_of(M.fmt, M.ast[idx as i64] as i64), out); }
    else if kind == 2 && idx >= 0 && idx < M.n_sub { out.append(M.sub_label[idx as i64].s[..]); }
    return put_str(dst, out[..]);
}

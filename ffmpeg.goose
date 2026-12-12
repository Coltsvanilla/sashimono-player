// FFmpeg、libass、PulseAudio(libpulse-simple)を、共有ライブラリのまま呼ぶ(C の層なし)。
// 構造体は u64 のポインタで持ち、中身は cmem.goose と ffconst.goose の位置で読み書きする。
// ライブラリの版(so の番号)は、ffconst.goose を作った FFmpeg に合わせてある。

struct Rat { num: i32, den: i32 }

extern "libavformat.so.63" {
    fn avformat_open_input(ps: u64&, url: const u8&, fmt: u64, opts: u64) -> i32;
    fn avformat_find_stream_info(ctx: u64, opts: u64) -> i32;
    fn avformat_close_input(ps: u64&);
    fn av_read_frame(ctx: u64, pkt: u64) -> i32;
    fn av_seek_frame(ctx: u64, stream: i32, ts: i64, flags: i32) -> i32;
    fn av_find_best_stream(ctx: u64, kind: i32, wanted: i32, related: i32, dec: u64, flags: i32) -> i32;
    fn av_guess_frame_rate(ctx: u64, st: u64, frame: u64) -> Rat;
    fn avformat_version() -> u32;
}
extern "libavcodec.so.63" {
    fn avcodec_find_decoder(id: i32) -> u64;
    fn avcodec_alloc_context3(codec: u64) -> u64;
    fn avcodec_free_context(ctx: u64&);
    fn avcodec_parameters_to_context(ctx: u64, par: u64) -> i32;
    fn avcodec_open2(ctx: u64, codec: u64, opts: u64) -> i32;
    fn avcodec_send_packet(ctx: u64, pkt: u64) -> i32;
    fn avcodec_receive_frame(ctx: u64, frame: u64) -> i32;
    fn avcodec_flush_buffers(ctx: u64);
    fn avcodec_decode_subtitle2(ctx: u64, sub: u64, got: i32&, pkt: u64) -> i32;
    fn avsubtitle_free(sub: u64);
    fn avcodec_descriptor_get(id: i32) -> u64;
    fn avcodec_get_name(id: i32) -> u64;
    fn av_packet_alloc() -> u64;
    fn av_packet_free(pkt: u64&);
    fn av_packet_unref(pkt: u64);
    fn avcodec_version() -> u32;
}
extern "libavutil.so.61" {
    fn av_frame_alloc() -> u64;
    fn av_frame_free(f: u64&);
    fn av_frame_unref(f: u64);
    fn av_frame_move_ref(dst: u64, src: u64);
    fn av_strerror(err: i32, buf: u8&, size: u64) -> i32;
    fn av_log_set_level(level: i32);
    fn avutil_version() -> u32;
    fn av_dict_get(m: u64, key: const u8&, prev: u64, flags: i32) -> u64;
    fn av_rescale_q(a: i64, bq: Rat, cq: Rat) -> i64;
    fn av_channel_layout_default(ch: u64, n: i32);
    fn av_channel_layout_copy(dst: u64, src: u64) -> i32;
    fn av_channel_layout_compare(a: u64, b: u64) -> i32;
    fn av_channel_layout_uninit(ch: u64);
}
extern "libswscale.so.10" {
    fn sws_getCachedContext(ctx: u64, sw: i32, sh: i32, sfmt: i32, dw: i32, dh: i32, dfmt: i32, flags: i32, sf: u64, df: u64, param: u64) -> u64;
    fn sws_freeContext(ctx: u64);
    fn sws_getCoefficients(cs: i32) -> u64;
    fn sws_setColorspaceDetails(ctx: u64, inv_table: u64, src_range: i32, table: u64, dst_range: i32, brightness: i32, contrast: i32, saturation: i32) -> i32;
    fn sws_scale(ctx: u64, src: u64, src_stride: u64, y: i32, h: i32, dst: u64, dst_stride: u64) -> i32;
}
extern "libswresample.so.7" {
    fn swr_alloc_set_opts2(ps: u64&, out_ch: u64, out_fmt: i32, out_rate: i32, in_ch: u64, in_fmt: i32, in_rate: i32, log_offset: i32, log_ctx: u64) -> i32;
    fn swr_init(s: u64) -> i32;
    fn swr_free(ps: u64&);
    fn swr_get_out_samples(s: u64, in_samples: i32) -> i32;
    fn swr_convert(s: u64, out: u64, out_count: i32, inp: u64, in_count: i32) -> i32;
}
extern "libass.so.9" {
    fn ass_library_init() -> u64;
    fn ass_library_done(lib: u64);
    fn ass_add_font(lib: u64, name: const u8&, data: u64, size: u64);
    fn ass_renderer_init(lib: u64) -> u64;
    fn ass_renderer_done(r: u64);
    fn ass_set_fonts(r: u64, default_font: u64, family: const u8&, dfp: i32, config: u64, update: i32);
    fn ass_set_frame_size(r: u64, w: i32, h: i32);
    fn ass_set_storage_size(r: u64, w: i32, h: i32);
    fn ass_new_track(lib: u64) -> u64;
    fn ass_free_track(t: u64);
    fn ass_process_codec_private(t: u64, data: u64, size: i32);
    fn ass_process_chunk(t: u64, data: u64, size: i32, start: i64, dur: i64);
    fn ass_flush_events(t: u64);
    fn ass_render_frame(r: u64, t: u64, now: i64, change: i32&) -> u64;
}
extern "libpulse-simple.so.0" {
    fn pa_simple_new(server: u64, name: const u8&, dir: i32, dev: u64, stream: const u8&, ss: const PaSpec&, map: u64, attr: const PaAttr&, err: i32&) -> u64;
    fn pa_simple_write(s: u64, data: const f32&, bytes: u64, err: i32&) -> i32;
    fn pa_simple_get_latency(s: u64, err: i32&) -> u64;
    fn pa_simple_flush(s: u64, err: i32&) -> i32;
    fn pa_simple_free(s: u64);
}
struct PaSpec { format: i32, rate: u32, channels: u8, pad 3 }
struct PaAttr { maxlength: u32, tlength: u32, prebuf: u32, minreq: u32, fragsize: u32 }

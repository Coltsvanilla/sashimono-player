// 指物プレーヤー: 動画と音楽のプレーヤー (Goose)
//
// 映像と音と字幕は media.c (FFmpeg + libass + SDL3 の音) が受け持ち、
// ここは窓 (gfx)、操作 (ui)、再生リスト、ファイルの選択をする。
//
//   sashimono-player [ファイル ...]
//     ファイルが 1 つなら、同じフォルダーの動画・音楽を再生リストにして、そのファイルから始める。
//     2 つ以上なら、その順番の再生リストにする。なければ、ファイルを選ぶ画面が出る。
//   試験用: --frames N (N フレームで終わる)、--shot 出力.png (最後の画面を保存)
//
// キー: Space 再生/一時停止  ← → 5 秒戻る/進む(Shift で 30 秒)  ↑ ↓ 音量  M 消音
//       F または F11 または ダブルクリック 全画面  Esc 全画面をやめる/終わる
//       N / P 次/前  L 再生リスト  O ファイルを選ぶ  S 字幕を切り替え  A 音声を切り替え  Q 終わる

import std;
import os;
import gfx;
import ui;

extern fn sm_open(path: const u8&, info: i64&) -> i64;
extern fn sm_close(h: i64);
extern fn sm_error(dst: u8&, cap: i64) -> i64;
extern fn sm_seek(h: i64, t: f64);
extern fn sm_pause(h: i64);
extern fn sm_play(h: i64);
extern fn sm_set_volume(h: i64, v: f64);
extern fn sm_clock(h: i64) -> f64;
extern fn sm_state(h: i64) -> i32;
extern fn sm_select_audio(h: i64, idx: i32);
extern fn sm_tick(h: i64) -> i32;
extern fn sm_frame_copy(h: i64, dst: u8&, cap: i64) -> i32;
extern fn sm_cover_copy(h: i64, dst: u8&, cap: i64) -> i32;
extern fn sm_sub_count(h: i64) -> i32;
extern fn sm_sub_select(h: i64, idx: i32);
extern fn sm_sub_load(h: i64, path: const u8&) -> i32;
extern fn sm_sub_render(h: i64, w: i32, hh: i32, t: f64, dst: u8&, cap: i64) -> i32;
extern fn sm_meta(h: i64, kind: i32, dst: u8&, cap: i64) -> i64;
extern fn sm_track_label(h: i64, kind: i32, idx: i32, dst: u8&, cap: i64) -> i64;

let FONT_PATH = "/usr/share/fonts/noto-cjk/NotoSansCJKjp-Regular.otf";

// 映像を四角に貼るだけの描き方。rect は (左, 上, 右, 下) を -1..1 で。
struct Vtx { pos: float2, uv: float2 }
struct Place { rect: float4 }

// 文字列の入れ物 (大きさの決まった入れ物なら、配列に入れて番号で取り出せる)
struct Path { s: u8[..1024] }
struct Entry { name: u8[..300], dir: bool }

fn path_of(a: const u8[:], b: const u8[:], c: const u8[:]) -> Path {
    var p = Path { s: [] };
    if a.len + b.len + c.len <= 1000 {
        p.s.append(a);
        p.s.append(b);
        p.s.append(c);
    }
    return p;
}

// 開いたメディアの情報 (media.c の info から)
struct Media {
    h: i64,
    has_video: bool,
    vw: i64, vh: i64,
    has_cover: bool,
    cw: i64, ch: i64,
    n_audio: i64,
    n_sub: i64,
    dur: f64,
}

fn is_media(name: const u8[:]) -> bool {
    var l: u8[>..] = [];
    l.append(name);
    to_lower(l);
    return ends_with(l, ".mp4") || ends_with(l, ".mkv") || ends_with(l, ".webm") || ends_with(l, ".mov") ||
           ends_with(l, ".avi") || ends_with(l, ".m4v") || ends_with(l, ".ts") || ends_with(l, ".mts") ||
           ends_with(l, ".m2ts") || ends_with(l, ".mpg") || ends_with(l, ".mpeg") || ends_with(l, ".wmv") ||
           ends_with(l, ".flv") || ends_with(l, ".ogv") || ends_with(l, ".3gp") ||
           ends_with(l, ".mp3") || ends_with(l, ".flac") || ends_with(l, ".m4a") || ends_with(l, ".ogg") ||
           ends_with(l, ".oga") || ends_with(l, ".opus") || ends_with(l, ".wav") || ends_with(l, ".aac") ||
           ends_with(l, ".wma") || ends_with(l, ".mka");
}

// 最後の '/' までを除いた名前
fn base_name(path: const u8[:]) -> u8[:] {
    var i = path.len;
    while i > 0 {
        if path[i - 1] == '/' { return path[i..]; }
        i--;
    }
    return path[..];
}

// 最後の '/' の手前までのフォルダー。なければ "."
fn dir_name(path: const u8[:]) -> u8[:] {
    var i = path.len;
    while i > 0 {
        if path[i - 1] == '/' {
            if i == 1 { return path[..1]; }
            return path[..i - 1];
        }
        i--;
    }
    return ".";
}

// 拡張子を除いた部分 (字幕ファイルの名前を探すのに使う)
fn stem(path: const u8[:]) -> u8[:] {
    var i = path.len;
    while i > 0 {
        if path[i - 1] == '/' { return path[..]; }
        if path[i - 1] == '.' { return path[..i - 1]; }
        i--;
    }
    return path[..];
}

fn fmt_time(out: u8[>..]&, t: f64) {
    var s = t as i64;
    if s < 0 { s = 0; }
    let h = s / 3600;
    let m = (s / 60) % 60;
    let sec = s % 60;
    if h > 0 {
        format(out, h, ":");
        format_int(out, m, 10, 2, '0');
    } else {
        format(out, m);
    }
    out.push(':');
    format_int(out, sec, 10, 2, '0');
}

// 言語の符号を、日本語の名前にする
fn lang_label(out: u8[>..]&, label: const u8[:]) {
    if starts_with(label, "jpn") { out.append("日本語"); out.append(label[3..]); }
    else if starts_with(label, "eng") { out.append("英語"); out.append(label[3..]); }
    else if starts_with(label, "chi") || starts_with(label, "zho") { out.append("中国語"); out.append(label[3..]); }
    else if starts_with(label, "kor") { out.append("韓国語"); out.append(label[3..]); }
    else if starts_with(label, "und") { out.append("不明"); out.append(label[3..]); }
    else { out.append(label); }
}

fn track_text(out: u8[>..]&, h: i64, kind: i32, idx: i64) {
    var buf: u8[>..] = [];
    buf.resize(256, 0);
    let n = sm_track_label(h, kind, idx as i32, buf[0], 256);
    lang_label(out, buf[..n]);
    if n == 0 { out.append("トラック"); format(out, idx + 1); }
}

fn meta_text(h: i64, kind: i32, out: u8[>..]&) {
    var buf: u8[>..] = [];
    buf.resize(512, 0);
    let n = sm_meta(h, kind, buf[0], 512);
    out.append(buf[..n]);
}

// 開く。成功なら true。失敗したら err に理由。
fn open_media(path: const u8[:], m: Media&, err: u8[>..]&) -> bool {
    var cpath: u8[>..] = [];
    cpath.append(path);
    cpath.push(0);
    var info: i64[16] = [0; 16];
    let h = sm_open(cpath[0], info[0]);
    if h == 0 {
        var buf: u8[>..] = [];
        buf.resize(256, 0);
        let n = sm_error(buf[0], 256);
        err.append(buf[..n]);
        return false;
    }
    m.h = h;
    m.has_video = info[0] != 0;
    m.vw = info[1]; m.vh = info[2];
    m.n_audio = info[5];
    m.n_sub = info[6];
    m.dur = info[7] / 1000.0;
    m.has_cover = info[8] != 0;
    m.cw = info[9]; m.ch = info[10];
    // 同じ名前の字幕のファイルがあれば足す
    let base = stem(path);
    var tried = 0;
    for ext in [".srt", ".ass", ".ssa", ".vtt"] {
        if tried == 0 {
            var sp: u8[>..] = [];
            sp.append(base);
            sp.append(ext);
            if file_exists(sp) {
                sp.push(0);
                let idx = sm_sub_load(h, sp[0]);
                if idx >= 0 { tried = 1; }
            }
        }
    }
    m.n_sub = sm_sub_count(h);
    return true;
}

// 開く画面のための、フォルダーの中身 (フォルダーが先。名前の最後に '/')
fn scan_dir(cwd: const u8[:], entries: Entry[>..]&) {
    entries.clear();
    var names: u8[>..] = [];
    if !list_dir(cwd, names) { return; }
    each_split(names, '\n') {
        if it.len > 0 && it[0] != '.' {
            if it.len < 290 && is_dir(str(cwd, "/", it)) {
                var e = Entry { name: [], dir: true };
                e.name.append(it);
                entries.push(e);
            }
        }
    };
    each_split(names, '\n') {
        if it.len > 0 && it.len < 290 && it[0] != '.' && is_media(it) {
            if !is_dir(str(cwd, "/", it)) {
                var e = Entry { name: [], dir: false };
                e.name.append(it);
                entries.push(e);
            }
        }
    };
}

fn main() {
    var frames = -1;
    var nobar = false;
    var start_seek = -1.0;
    var start_sub = -2;
    var start_panel = -1;
    var start_cwd: u8[>..] = [];
    var shot: u8[>..] = [];
    var files: Path[>..] = [];
    let argv = args();
    var ai = 1;
    while ai < argv.len {
        if argv[ai] == "--frames" && ai + 1 < argv.len {
            let n, ok = parse_int(argv[ai + 1]);
            if ok { frames = n; }
            ai += 2;
        } else if argv[ai] == "--nobar" {
            nobar = true;
            ai++;
        } else if argv[ai] == "--seek" && ai + 1 < argv.len {
            let v, ok = parse_flt(argv[ai + 1]);
            if ok { start_seek = v; }
            ai += 2;
        } else if argv[ai] == "--sub" && ai + 1 < argv.len {
            let n, ok = parse_int(argv[ai + 1]);
            if ok { start_sub = n; }
            ai += 2;
        } else if argv[ai] == "--panel" && ai + 1 < argv.len {
            let n, ok = parse_int(argv[ai + 1]);
            if ok { start_panel = n; }
            ai += 2;
        } else if argv[ai] == "--cwd" && ai + 1 < argv.len {
            start_cwd.append(argv[ai + 1]);
            ai += 2;
        } else if argv[ai] == "--shot" && ai + 1 < argv.len {
            shot.append(argv[ai + 1]);
            ai += 2;
        } else {
            files.push(path_of(argv[ai], "", ""));
            ai++;
        }
    }

    guard gfx::open("指物プレーヤー", 960, 540, gfx::WINDOW_RESIZABLE) else {
        write_stderr(str("gfx: ", gfx::error(), "\n"));
        return;
    }
    defer gfx::close();

    // --- ui: 日本語のフォント (Noto Sans CJK JP)。ひらがな・カタカナ・記号・漢字を焼く
    var scale: f32 = gfx::display_scale();
    if scale < 1.0 { scale = 1.0; }
    let atlas = ui::create_font_atlas();
    defer ui::destroy(atlas);
    let ranges: u32[8] = [32, 126, 12288, 12543, 65280, 65519, 19968, 40879];
    let font = ui::add_font_from_file(atlas, FONT_PATH, 17.0, ui::FontConfig {}, ranges);
    var ctx = ui::Context { 0 };
    if font.id != 0 && ui::bake(atlas, scale) {
        ctx = ui::create_context(font);
        ui::set_scale(ctx, scale);
    }
    if ctx.id == 0 { ctx = ui::create(16.0, scale); }
    guard ctx.id != 0 else {
        write_stderr(str("ui: ", ui::error(), "\n"));
        return;
    }
    defer ui::destroy(ctx);
    var style = ui::style(ctx);
    style.window.fixed_background = ui::style_item_color(ui::rgba(14, 14, 18, 215));
    ui::set_style(ctx, style);

    // --- 映像を貼る道具
    let vs = embed_shader("vert", """
        layout(location = 0) in vec2 a_pos;
        layout(location = 1) in vec2 a_uv;
        layout(set = 1, binding = 0) uniform Place { vec4 rect; };
        layout(location = 0) out vec2 v_uv;
        void main() {
            v_uv = a_uv;
            gl_Position = vec4(mix(rect.x, rect.z, a_pos.x), mix(rect.y, rect.w, a_pos.y), 0.0, 1.0);
        }
        """);
    let fs = embed_shader("frag", """
        layout(location = 0) in vec2 v_uv;
        layout(set = 2, binding = 0) uniform sampler2D tex;
        layout(location = 0) out vec4 result;
        void main() { result = texture(tex, v_uv); }
        """);
    let quad: Vtx[4] = [Vtx { float2 { 0.0, 0.0 }, float2 { 0.0, 0.0 } },
                        Vtx { float2 { 1.0, 0.0 }, float2 { 1.0, 0.0 } },
                        Vtx { float2 { 0.0, 1.0 }, float2 { 0.0, 1.0 } },
                        Vtx { float2 { 1.0, 1.0 }, float2 { 1.0, 1.0 } }];
    let quad_buf = gfx::vertex_buffer(bytes_of(quad));
    let pipe_video = gfx::pipeline(vs, fs, gfx::PipelineDesc { primitive: gfx::TRIANGLE_STRIP });
    let pipe_over = gfx::pipeline(vs, fs, gfx::PipelineDesc { primitive: gfx::TRIANGLE_STRIP,
                                                              blend: gfx::BLEND_ALPHA });
    let samp = gfx::sampler(gfx::LINEAR, gfx::CLAMP);

    // --- 再生リストと、ファイルを選ぶ画面
    var playlist: Path[>..] = [];
    var cur = -1;
    if files.len == 1 {
        let dir = dir_name(files[0].s);
        var names: u8[>..] = [];
        if list_dir(dir, names) {
            let want = base_name(files[0].s);
            each_split(names, '\n') {
                if it.len > 0 && is_media(it) {
                    if it == want { cur = playlist.len; }
                    playlist.push(path_of(dir, "/", it));
                }
            };
        }
        if cur < 0 {
            playlist.push(files[0]);
            cur = playlist.len - 1;
        }
    } else {
        for f in files { playlist.push(f); }
        if playlist.len > 0 { cur = 0; }
    }
    var cwd: u8[>..] = [];
    if start_cwd.len > 0 { cwd.append(start_cwd); }
    else if !env("HOME", cwd) || cwd.len == 0 { cwd.append("/"); }
    var entries: Entry[>..] = [];
    scan_dir(cwd, entries);
    var panel = 0;                       // 0 なし, 1 再生リスト, 2 ファイルを選ぶ
    if playlist.len == 0 { panel = 2; }
    if start_panel >= 0 { panel = start_panel; }

    // --- 状態
    var m = Media { 0, false, 0, 0, false, 0, 0, 0, 0, 0.0 };
    var message: u8[>..] = [];
    var title: u8[>..] = [];
    var frame: u8[>..] = [];             // 映像の 1 コマ (RGBA)
    var vtex = gfx::Texture { 0 };
    var cover_tex = gfx::Texture { 0 };
    var subbuf: u8[>..] = [];            // 字幕の絵 (RGBA)
    var subtex = gfx::Texture { 0 };
    var sub_w = 0;
    var sub_h = 0;
    var sub_sel = -1;
    var audio_sel = 0;
    var volume: f32 = 1.0;
    var muted = false;
    var drag_seek = false;
    var drag_pos: f32 = 0.0;
    var idle = 0.0;                      // 操作がなかった秒数
    var last_click = -10.0;
    var want_open = cur;                 // 開きたい再生リストの番号 (-1: なし)
    var browse_dir_changed = false;
    var drawn = 0;
    var quit = false;
    var have_media = false;
    var last_clock = 0.0;

    while gfx::frame() {
        ui::input_from_gfx(ctx);
        let size = gfx::screen_size();
        let sw = size.x as f32;
        let sh = size.y as f32;
        let dt = gfx::delta_time();

        // ---- 開く
        if want_open >= 0 && want_open < playlist.len {
            if have_media {
                sm_close(m.h);
                have_media = false;
            }
            if vtex.id != 0 { gfx::release(vtex); vtex = gfx::Texture { 0 }; }
            if cover_tex.id != 0 { gfx::release(cover_tex); cover_tex = gfx::Texture { 0 }; }
            if subtex.id != 0 { gfx::release(subtex); subtex = gfx::Texture { 0 }; }
            sub_w = 0; sub_h = 0;
            message.clear();
            cur = want_open;
            if open_media(playlist[cur].s, m, message) {
                have_media = true;
                title.clear();
                meta_text(m.h, 0, title);
                if title.len == 0 { title.append(base_name(playlist[cur].s)); }
                var art: u8[>..] = [];
                meta_text(m.h, 1, art);
                if art.len > 0 { title.append(" / "); title.append(art); }
                gfx::set_title(str(title, " - 指物プレーヤー"));
                if m.has_video {
                    frame.resize(m.vw * m.vh * 4, 0);
                    vtex = gfx::texture2d(m.vw, m.vh);
                }
                if m.has_cover {
                    var cbuf: u8[>..] = [];
                    cbuf.resize(m.cw * m.ch * 4, 0);
                    if sm_cover_copy(m.h, cbuf[0], cbuf.len) == 1 {
                        cover_tex = gfx::texture2d(m.cw, m.ch);
                        gfx::update_texture(cover_tex, cbuf);
                    }
                }
                sub_sel = if m.n_sub > 0 { 0 } else { -1 };
                sm_sub_select(m.h, sub_sel as i32);
                audio_sel = 0;
                sm_set_volume(m.h, if muted { 0.0 } else { volume as f64 });
                if start_sub >= -1 { sub_sel = start_sub; sm_sub_select(m.h, sub_sel as i32); }
                if start_seek >= 0.0 { sm_seek(m.h, start_seek); }
                sm_play(m.h);
            } else {
                title.clear();
                title.append(base_name(playlist[cur].s));
            }
            want_open = -1;
        }

        // ---- 入力 (ui が使っていないとき)
        let md = gfx::mouse_delta();
        if md.x != 0.0 || md.y != 0.0 || gfx::mouse_pressed(gfx::MOUSE_LEFT) { idle = 0.0; }
        let typing = ui::wants_keyboard(ctx);
        var toggle_full = false;
        if !typing {
            if gfx::key_pressed("Q") { quit = true; }
            if gfx::key_pressed("Escape") {
                if gfx::fullscreen() { toggle_full = true; } else { quit = true; }
            }
            if gfx::key_pressed("F") || gfx::key_pressed("F11") { toggle_full = true; }
            if gfx::key_pressed("L") { panel = if panel == 1 { 0 } else { 1 }; }
            if gfx::key_pressed("O") { panel = if panel == 2 { 0 } else { 2 }; }
            if gfx::key_pressed("N") && cur + 1 < playlist.len { want_open = cur + 1; }
            if gfx::key_pressed("P") && cur > 0 { want_open = cur - 1; }
            if have_media {
                let shift = gfx::key_down("Left Shift") || gfx::key_down("Right Shift");
                let step = if shift { 30.0 } else { 5.0 };
                if gfx::key_pressed("Space") {
                    if sm_state(m.h) == 0 { sm_pause(m.h); } else { sm_play(m.h); }
                }
                if gfx::key_pressed("Left") { sm_seek(m.h, sm_clock(m.h) - step); }
                if gfx::key_pressed("Right") { sm_seek(m.h, sm_clock(m.h) + step); }
                if gfx::key_pressed("Up") { volume = min(volume + 0.05, 1.0); muted = false; }
                if gfx::key_pressed("Down") { volume = max(volume - 0.05, 0.0); }
                if gfx::key_pressed("M") { muted = !muted; }
                if gfx::key_pressed("S") && m.n_sub > 0 {
                    sub_sel = if sub_sel + 1 >= m.n_sub { -1 } else { sub_sel + 1 };
                    sm_sub_select(m.h, sub_sel as i32);
                }
                if gfx::key_pressed("A") && m.n_audio > 1 {
                    audio_sel = (audio_sel + 1) % m.n_audio;
                    sm_select_audio(m.h, audio_sel as i32);
                }
                sm_set_volume(m.h, if muted { 0.0 } else { volume as f64 });
            }
            if gfx::key_pressed("Space") || gfx::key_pressed("Left") || gfx::key_pressed("Right") ||
               gfx::key_pressed("Up") || gfx::key_pressed("Down") { idle = 0.0; }
        }
        // 映像の上のクリック: 一時停止、ダブルクリックで全画面
        if have_media && !ui::wants_mouse(ctx) && gfx::mouse_pressed(gfx::MOUSE_LEFT) {
            let now = gfx::time();
            if sm_state(m.h) == 0 { sm_pause(m.h); } else { sm_play(m.h); }
            if now - last_click < 0.35 { toggle_full = true; }
            last_click = now;
        }
        if have_media && !ui::wants_mouse(ctx) && gfx::mouse_wheel() != 0.0 {
            volume = min(max(volume + gfx::mouse_wheel() * 0.05, 0.0), 1.0);
            muted = false;
            sm_set_volume(m.h, volume as f64);
            idle = 0.0;
        }
        if toggle_full { gfx::set_fullscreen(!gfx::fullscreen()); idle = 0.0; }

        // ---- 映像と字幕
        var vrect = float4 { 0.0, 0.0, 0.0, 0.0 };
        var have_video = false;
        var dw = 0;
        var dh = 0;
        if have_media {
            if sm_tick(m.h) == 1 && m.has_video && vtex.id != 0 {
                if sm_frame_copy(m.h, frame[0], frame.len) == 1 { gfx::update_texture(vtex, frame); }
            }
            idle += dt;
            last_clock = sm_clock(m.h);
            if sm_state(m.h) == 2 && cur + 1 < playlist.len { want_open = cur + 1; }
            if m.has_video && vtex.id != 0 {
                let k = min(sw / m.vw as f32, sh / m.vh as f32);
                dw = (m.vw as f32 * k) as i64;
                dh = (m.vh as f32 * k) as i64;
                if dw < 1 { dw = 1; }
                if dh < 1 { dh = 1; }
                let x0 = (size.x as i64 - dw) / 2;
                let y0 = (size.y as i64 - dh) / 2;
                vrect = float4 { x0 as f32 / sw * 2.0 - 1.0, 1.0 - y0 as f32 / sh * 2.0,
                                 (x0 + dw) as f32 / sw * 2.0 - 1.0, 1.0 - (y0 + dh) as f32 / sh * 2.0 };
                have_video = true;
                if sub_w != dw || sub_h != dh {
                    if subtex.id != 0 { gfx::release(subtex); }
                    subtex = gfx::texture2d(dw, dh);
                    subbuf.resize(dw * dh * 4, 0);
                    sub_w = dw; sub_h = dh;
                }
                if sm_sub_render(m.h, dw as i32, dh as i32, sm_clock(m.h), subbuf[0], subbuf.len) == 1 {
                    gfx::update_texture(subtex, subbuf);
                }
            }
        }

        // ---- ui
        let show_bar = !nobar && (idle < 3.0 || !have_media || sm_state(m.h) != 0 || panel != 0);
        let su = ui::scale(ctx);
        let wu = sw / su;
        let hu = sh / su;
        gfx::set_cursor_visible(show_bar);
        if show_bar {
            let bar_h: f32 = 104.0;
            let side_w: f32 = min(380.0, wu * 0.5);
            let bar_flags = ui::WINDOW_NO_SCROLLBAR;
            if ui::begin(ctx, "controls", ui::rect(0.0, hu - bar_h, wu, bar_h), bar_flags) {
                // 1 行目: タイトルと時刻
                var now: f64 = 0.0;
                if have_media { now = sm_clock(m.h); }
                if drag_seek { now = drag_pos as f64; }
                var tl: u8[>..] = [];
                fmt_time(tl, now);
                tl.append(" / ");
                fmt_time(tl, m.dur);
                ui::layout_row(ctx, ui::DYNAMIC, 22.0, [0.78, 0.22]);
                if have_media {
                    ui::label(ctx, title, ui::TEXT_LEFT);
                } else if message.len > 0 {
                    ui::label(ctx, message, ui::TEXT_LEFT);
                } else {
                    ui::label(ctx, "ファイルを選んでください (O キー)", ui::TEXT_LEFT);
                }
                ui::label(ctx, tl, ui::TEXT_RIGHT);
                // 2 行目: シークの棒
                ui::layout_row_dynamic(ctx, 22.0, 1);
                if have_media && m.dur > 0.0 {
                    var pos: f32 = if drag_seek { drag_pos } else { now as f32 };
                    if ui::slider_float(ctx, 0.0, pos, m.dur as f32, 0.5) {
                        drag_seek = true;
                        drag_pos = pos;
                    }
                    if drag_seek && !gfx::mouse_down(gfx::MOUSE_LEFT) {
                        sm_seek(m.h, drag_pos as f64);
                        drag_seek = false;
                    }
                } else {
                    var zero: f32 = 0.0;
                    ui::slider_float(ctx, 0.0, zero, 1.0, 1.0);
                }
                // 3 行目: ボタン
                let ratios: f32[9] = [0.07, 0.11, 0.07, 0.17, 0.14, 0.14, 0.14, 0.08, 0.08];
                ui::layout_row(ctx, ui::DYNAMIC, 30.0, ratios);
                if ui::button_label(ctx, "前へ") && cur > 0 { want_open = cur - 1; }
                if have_media && sm_state(m.h) == 0 {
                    if ui::button_label(ctx, "一時停止") { sm_pause(m.h); }
                } else {
                    if ui::button_label(ctx, "再生") && have_media { sm_play(m.h); }
                }
                if ui::button_label(ctx, "次へ") && cur + 1 < playlist.len { want_open = cur + 1; }
                // 音量
                var vol: f32 = if muted { 0.0 } else { volume };
                if ui::slider_float(ctx, 0.0, vol, 1.0, 0.02) {
                    volume = vol;
                    muted = false;
                    if have_media { sm_set_volume(m.h, volume as f64); }
                }
                // 字幕
                var sl: u8[>..] = [];
                if sub_sel >= 0 && have_media { sl.append("字幕: "); track_text(sl, m.h, 2, sub_sel); }
                else { sl.append("字幕: なし"); }
                if ui::combo_begin_label(ctx, sl, float2 { 300.0, 180.0 }) {
                    ui::layout_row_dynamic(ctx, 26.0, 1);
                    if ui::combo_item_label(ctx, "なし", ui::TEXT_LEFT) {
                        sub_sel = -1;
                        if have_media { sm_sub_select(m.h, -1); }
                    }
                    if have_media {
                        for i in m.n_sub {
                            var t: u8[>..] = [];
                            track_text(t, m.h, 2, i);
                            if ui::combo_item_label(ctx, t, ui::TEXT_LEFT) {
                                sub_sel = i;
                                sm_sub_select(m.h, i as i32);
                            }
                        }
                    }
                    ui::combo_end(ctx);
                }
                // 音声
                var al: u8[>..] = [];
                if have_media && m.n_audio > 0 { al.append("音声: "); track_text(al, m.h, 1, audio_sel); }
                else { al.append("音声: なし"); }
                if ui::combo_begin_label(ctx, al, float2 { 300.0, 180.0 }) {
                    ui::layout_row_dynamic(ctx, 26.0, 1);
                    if have_media {
                        for i in m.n_audio {
                            var t: u8[>..] = [];
                            track_text(t, m.h, 1, i);
                            if ui::combo_item_label(ctx, t, ui::TEXT_LEFT) {
                                audio_sel = i;
                                sm_select_audio(m.h, i as i32);
                            }
                        }
                    }
                    ui::combo_end(ctx);
                }
                if ui::button_label(ctx, "一覧") { panel = if panel == 0 { 1 } else { 0 }; }
                if ui::button_label(ctx, "全画面") { gfx::set_fullscreen(!gfx::fullscreen()); }
            }
            ui::end(ctx);

            if panel != 0 {
                let ph = hu - bar_h;
                if ui::begin(ctx, "panel", ui::rect(wu - side_w, 0.0, side_w, ph), ui::WINDOW_BORDER) {
                    ui::layout_row_dynamic(ctx, 28.0, 2);
                    if ui::option_label(ctx, "再生リスト", panel == 1) { panel = 1; }
                    if ui::option_label(ctx, "ファイルを選ぶ", panel == 2) { panel = 2; }
                    if panel == 1 {
                        if playlist.len == 0 {
                            ui::layout_row_dynamic(ctx, 26.0, 1);
                            ui::label(ctx, "空です。「ファイルを選ぶ」から足してください", ui::TEXT_LEFT);
                        }
                        for i in playlist.len {
                            ui::layout_row_dynamic(ctx, 26.0, 1);
                            var on = i == cur;
                            if ui::selectable_label(ctx, base_name(playlist[i].s), ui::TEXT_LEFT, on) {
                                want_open = i;
                            }
                        }
                    } else {
                        ui::layout_row_dynamic(ctx, 24.0, 1);
                        ui::label(ctx, cwd, ui::TEXT_LEFT);
                        ui::layout_row_dynamic(ctx, 28.0, 2);
                        if ui::button_label(ctx, "上のフォルダー") {
                            let up = dir_name(cwd);
                            var nc: u8[>..] = [];
                            nc.append(up);
                            cwd.clear();
                            cwd.append(nc);
                            browse_dir_changed = true;
                        }
                        if ui::button_label(ctx, "ここを全部再生") {
                            playlist.clear();
                            for e in entries {
                                if !e.dir { playlist.push(path_of(cwd, "/", e.name)); }
                            }
                            if playlist.len > 0 { want_open = 0; panel = 1; }
                        }
                        for i in entries.len {
                            ui::layout_row_dynamic(ctx, 26.0, 1);
                            var off = false;
                            var label: u8[>..] = [];
                            label.append(entries[i].name);
                            if entries[i].dir { label.push('/'); }
                            if ui::selectable_label(ctx, label, ui::TEXT_LEFT, off) {
                                let e = entries[i];
                                if e.dir {
                                    var nc: u8[>..] = [];
                                    if cwd == "/" { nc.append("/"); nc.append(e.name); }
                                    else { nc.append(cwd); nc.append("/"); nc.append(e.name); }
                                    cwd.clear();
                                    cwd.append(nc);
                                    browse_dir_changed = true;
                                } else {
                                    // このフォルダーの中の動画・音楽を再生リストにして、これから始める
                                    playlist.clear();
                                    var pick = 0;
                                    for k in entries.len {
                                        if !entries[k].dir {
                                            if k == i { pick = playlist.len; }
                                            playlist.push(path_of(cwd, "/", entries[k].name));
                                        }
                                    }
                                    want_open = pick;
                                    panel = 1;
                                }
                            }
                        }
                    }
                }
                ui::end(ctx);
            }
        }
        if browse_dir_changed {
            if cwd.len == 0 { cwd.append("/"); }
            scan_dir(cwd, entries);
            browse_dir_changed = false;
        }

        // ---- 描く
        gfx::begin_screen(float4 { 0.0, 0.0, 0.0, 1.0 });
        if have_video {
            gfx::bind(pipe_video);
            gfx::bind_vertex_buffer(quad_buf);
            gfx::bind_texture(gfx::FRAGMENT, 0, vtex, samp);
            gfx::uniforms(gfx::VERTEX, 0, Place { vrect });
            gfx::draw(4);
            if sub_sel >= 0 && subtex.id != 0 {
                gfx::bind(pipe_over);
                gfx::bind_vertex_buffer(quad_buf);
                gfx::bind_texture(gfx::FRAGMENT, 0, subtex, samp);
                gfx::uniforms(gfx::VERTEX, 0, Place { vrect });
                gfx::draw(4);
            }
        } else if have_media && cover_tex.id != 0 {
            let side = min(sw, sh) * 0.6;
            let cw = side * min(m.cw as f32 / m.ch as f32, 1.0);
            let chh = side * min(m.ch as f32 / m.cw as f32, 1.0);
            let x0 = (sw - cw) / 2.0;
            let y0 = (sh - chh) / 2.0 - 30.0;
            let r = float4 { x0 / sw * 2.0 - 1.0, 1.0 - y0 / sh * 2.0,
                             (x0 + cw) / sw * 2.0 - 1.0, 1.0 - (y0 + chh) / sh * 2.0 };
            gfx::bind(pipe_video);
            gfx::bind_vertex_buffer(quad_buf);
            gfx::bind_texture(gfx::FRAGMENT, 0, cover_tex, samp);
            gfx::uniforms(gfx::VERTEX, 0, Place { r });
            gfx::draw(4);
        }
        gfx::end_pass();
        ui::render(ctx);

        drawn++;
        if quit || drawn == frames { break; }
    }

    if shot.len > 0 { gfx::screenshot(shot); }
    if have_media { sm_close(m.h); }
    print("drew ", drawn, " frames in ", gfx::time(), " s; clock ", last_clock);
}

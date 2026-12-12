// media.goose の試験(画面なし): ファイルを開いて、情報・映像・字幕・シーク・トラック名を調べる。
//   media_test ファイル [字幕のファイル]
import std;
import os;
import media;

fn main() {
    let a = args();
    var path: u8[>..] = [];
    path.append(a[1]);
    path.push(0);
    var info: i64[16] = [0; 16];
    let h = sm_open(path[..], info[..]);
    if h == 0 {
        var e: u8[>..] = [];
        e.resize(256, 0);
        let n = sm_error(e[..]);
        print("OPEN FAILED: ", e[..n]);
        return;
    }
    print("video=", info[0], " ", info[1], "x", info[2], " fps*1000=", info[3], " audio=", info[4], " n_audio=", info[5],
          " n_sub=", info[6], " dur_ms=", info[7], " cover=", info[8], " ", info[9], "x", info[10], " audio_mode=", info[13]);
    var buf: u8[>..] = [];
    buf.resize(256, 0);
    for kind in 2 {
        let n = sm_meta(h, kind as i32, buf[..]);
        print("meta ", kind, ": ", buf[..n]);
    }
    for i in info[5] { let n = sm_track_label(h, 1, i as i32, buf[..]); print("audio ", i, ": ", buf[..n]); }
    for i in info[6] { let n = sm_track_label(h, 2, i as i32, buf[..]); print("sub ", i, ": ", buf[..n]); }
    if info[8] != 0 {
        var cb: u8[>..] = [];
        cb.resize(info[9] * info[10] * 4, 0);
        print("cover_copy=", sm_cover_copy(h, cb[..]));
    }
    var frame: u8[>..] = [];
    frame.resize(info[1] * info[2] * 4 + 4, 0);
    sm_play(h);
    var shown = 0;
    var last_pts = -1.0;
    let t0 = clock();
    while clock() - t0 < 6.0 && sm_state(h) != 2 {
        if sm_tick(h) == 1 {
            shown++;
            last_pts = sm_frame_pts(h);
            if shown == 1 && info[0] != 0 {
                let r = sm_frame_copy(h, frame[..]);
                print("first frame copy=", r, " pixel0=", frame[0], ",", frame[1], ",", frame[2], ",", frame[3]);
            }
        }
        sleep_ms(5);
    }
    print("shown=", shown, " last_pts=", last_pts, " state=", sm_state(h), " clock=", sm_clock(h));
    sm_seek(h, 1.0);
    let t1 = clock();
    var after = 0;
    var first_after = -1.0;
    while clock() - t1 < 1.0 {
        if sm_tick(h) == 1 { after++; if first_after < 0.0 { first_after = sm_frame_pts(h); } }
        sleep_ms(5);
    }
    print("after seek(1.0): frames=", after, " first_pts=", first_after, " clock=", sm_clock(h));
    sm_close(h);
    print("closed");
}

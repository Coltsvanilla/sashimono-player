// C のメモリの読み書き。FFmpeg や libass の構造体は、Goose からは中が見えないので、
// ffconst.goose の「位置」を足したアドレスを読み書きして使う(libc の memcpy で、Goose の変数とのあいだを写す)。
// 確保と解放(malloc、free)もここ。

extern "libc.so.6" {
    fn peek_i32(dst: i32&, src: u64, n: u64) -> u64 = "memcpy";
    fn peek_u32(dst: u32&, src: u64, n: u64) -> u64 = "memcpy";
    fn peek_i64(dst: i64&, src: u64, n: u64) -> u64 = "memcpy";
    fn peek_u64(dst: u64&, src: u64, n: u64) -> u64 = "memcpy";
    fn peek_f64(dst: f64&, src: u64, n: u64) -> u64 = "memcpy";
    fn peek_u8(dst: u8&, src: u64, n: u64) -> u64 = "memcpy";
    fn poke_i32(dst: u64, src: const i32&, n: u64) -> u64 = "memcpy";
    fn poke_u8(dst: u64, src: const u8&, n: u64) -> u64 = "memcpy";
    fn c_malloc(n: u64) -> u64 = "malloc";
    fn c_free(p: u64) = "free";
    fn c_strlen(p: u64) -> u64 = "strlen";
}

fn rd_i32(p: u64) -> i32 { var v: i32 = 0; peek_i32(v, p, 4); v }
fn rd_u32(p: u64) -> u32 { var v: u32 = 0; peek_u32(v, p, 4); v }
fn rd_i64(p: u64) -> i64 { var v: i64 = 0; peek_i64(v, p, 8); v }
fn rd_u64(p: u64) -> u64 { var v: u64 = 0; peek_u64(v, p, 8); v }
fn wr_i32(p: u64, x: i32) { let v = x; poke_i32(p, v, 4); }

// NUL で終わる C の文字列(null は空)
fn rd_cstr(p: u64, out: u8[>..]&) {
    if p == 0 { return; }
    let n = c_strlen(p) as i64;
    if n <= 0 { return; }
    let start = out.len;
    out.resize(start + n, 0);
    peek_u8(out[start], p, n as u64);
}

extern "libc.so.6" {
    fn peek_f32(dst: f32&, src: u64, n: u64) -> u64 = "memcpy";
    fn addr_u8(p: u8&, q: u8&, n: u64) -> u64 = "memmove";
    fn addr_f32(p: f32&, q: f32&, n: u64) -> u64 = "memmove";
    fn poke_u64(dst: u64, src: const u64&, n: u64) -> u64 = "memcpy";
    fn c_memset(p: u64, c: i32, n: u64) -> u64 = "memset";
}
fn wr_u64(p: u64, x: u64) { let v = x; poke_u64(p, v, 8); }

// 文字列を dst に写す(NUL で終わらせる)。写した長さを返す
fn put_str(dst: u8[:], s: const u8[:]) -> i64 {
    if dst.len == 0 { return 0; }
    var n = s.len;
    if n > dst.len - 1 { n = dst.len - 1; }
    for i in n { dst[i] = s[i]; }
    dst[n] = 0;
    return n;
}

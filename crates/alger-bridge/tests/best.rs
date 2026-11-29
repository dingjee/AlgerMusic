//! 桥接层「最佳候选解析」（`bestAvailable`）与「动态音源」契约回归。
//!
//! 隔离方式（与 tests/metadata.rs 同纪律）：
//! - 显式 `--session-path` 指向 `.artifacts/oc-ios/bridge-tests/` 夹具；
//! - 官方 API / GD 音乐台 / 动态音源端点全部指向 **本地桩**（环境变量
//!   `ALGER_NETEASE_*_DOMAIN*` / `ALGER_GDSTUDIO_API_BASE` 与数据式
//!   `baseUrl=http://127.0.0.1:…`），不访问真实外部服务；
//! - 样本：赵雷《彩虹下面》1295824647 / 282880ms（单曲版全长）。

use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const TIMEOUT: Duration = Duration::from_secs(30);

/// 夹具目录：`.artifacts/oc-ios/bridge-tests/`。
fn fixture_dir() -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../.artifacts/oc-ios/bridge-tests")
        .join(format!("bridge-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

struct ChildGuard {
    child: Option<Child>,
}

impl Drop for ChildGuard {
    fn drop(&mut self) {
        if let Some(child) = self.child.as_mut() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

fn spawn_bridge(label: &str, env: &[(&str, &str)]) -> Probe {
    let session = fixture_dir().join(label).join("session.json");
    std::fs::create_dir_all(session.parent().unwrap()).unwrap();
    let _ = std::fs::remove_file(&session);
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_alger-bridge"));
    cmd.arg("--session-path").arg(&session);
    for (k, v) in env {
        cmd.env(k, v);
    }
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    let mut child = cmd.spawn().expect("spawn alger-bridge");
    let stdout = child.stdout.take().expect("stdout");
    let (tx, rx) = std::sync::mpsc::channel::<String>();
    std::thread::spawn(move || {
        let mut buf = String::new();
        let mut stdout = stdout;
        let mut chunk = [0u8; 4096];
        loop {
            match stdout.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    buf.push_str(&String::from_utf8_lossy(&chunk[..n]));
                    let _ = tx.send(buf.clone());
                }
            }
        }
    });
    Probe {
        guard: ChildGuard {
            child: Some(child),
        },
        rx,
        last: String::new(),
        seen: 0,
    }
}

struct Probe {
    guard: ChildGuard,
    rx: std::sync::mpsc::Receiver<String>,
    last: String,
    /// 已消费偏移：wait_for 只匹配并返回 **新增** 内容。
    seen: usize,
}

impl Probe {
    /// 等待 **本次调用之后** 新出现的包含 `needle` 的内容（已消费内容不重复匹配），
    /// 返回新增内容片段。
    fn wait_for(&mut self, needle: &str, timeout: Duration) -> String {
        let deadline = Instant::now() + timeout;
        while Instant::now() < deadline {
            if let Ok(text) = self.rx.recv_timeout(Duration::from_millis(200)) {
                let from = self.seen.min(self.last.len());
                let had = self.last[from..].contains(needle);
                self.last = text;
                if had || self.last[from..].contains(needle) {
                    let tail = self.last[from..].to_string();
                    self.seen = self.last.len();
                    return tail;
                }
            }
        }
        let from = self.seen.min(self.last.len());
        let tail = self.last[from..].to_string();
        self.seen = self.last.len();
        tail
    }
}

/// 路由行为：固定响应 / 按请求计数切换 / 延迟 / 截断。
#[derive(Clone)]
enum Route {
    Json(&'static str),
    /// JSON 响应 + 延迟（模拟慢源）。
    DelayedJson { body: &'static str, delay_ms: u64 },
    /// 音频：body 为完整字节；`range_total` 非零时回 content-range 伪装大小。
    Audio {
        content_type: &'static str,
        body: &'static [u8],
        range_total: u64,
        delay_ms: u64,
    },
    /// 截断音频：声明 content-length=claimed，实际只发 body（模拟坏链下载）。
    TruncatedAudio {
        content_type: &'static str,
        body: &'static [u8],
        claimed: u64,
    },
    /// 按命中次数切换响应（官方阶梯 free_trial → 可用 等）。
    Counted {
        counter: Arc<AtomicUsize>,
        responses: Vec<Route>,
    },
}

impl Route {
    fn json(s: &'static str) -> Route {
        Route::Json(s)
    }
    fn mp3(range_total: u64) -> Route {
        Route::Audio {
            content_type: "audio/mpeg",
            body: MP3_320_HEAD,
            range_total,
            delay_ms: 0,
        }
    }
    fn flac(range_total: u64) -> Route {
        Route::Audio {
            content_type: "audio/flac",
            body: FLAC_HEAD,
            range_total,
            delay_ms: 0,
        }
    }
    fn delayed_mp3(range_total: u64, delay_ms: u64) -> Route {
        Route::Audio {
            content_type: "audio/mpeg",
            body: MP3_320_HEAD,
            range_total,
            delay_ms,
        }
    }
}

/// 渲染路由为 (status, content_type, body, extra_headers)。
fn render_route(route: &Route) -> (&'static str, &'static str, Vec<u8>, Vec<String>) {
    match route {
        Route::Json(body) => ("200 OK", "application/json", body.as_bytes().to_vec(), Vec::new()),
        Route::DelayedJson { body, .. } => {
            ("200 OK", "application/json", body.as_bytes().to_vec(), Vec::new())
        }
        Route::Audio {
            content_type,
            body,
            range_total,
            ..
        } => {
            let mut headers = Vec::new();
            if *range_total > 0 {
                headers.push(format!(
                    "content-range: bytes 0-{}/{}",
                    body.len().saturating_sub(1),
                    range_total
                ));
            }
            ("200 OK", content_type, body.to_vec(), headers)
        }
        Route::TruncatedAudio {
            content_type,
            body,
            claimed,
        } => (
            "200 OK",
            content_type,
            body.to_vec(),
            vec![format!("content-length: {}", claimed)],
        ),
        Route::Counted { counter, responses } => {
            let n = counter.fetch_add(1, Ordering::SeqCst);
            match responses.get(n.min(responses.len() - 1)) {
                Some(inner) => render_route(inner),
                None => (
                    "500 Internal Server Error",
                    "text/plain",
                    b"bad counted route".to_vec(),
                    Vec::new(),
                ),
            }
        }
    }
}

fn route_delay(route: &Route) -> u64 {
    match route {
        Route::DelayedJson { delay_ms, .. } => *delay_ms,
        Route::Audio { delay_ms, .. } => *delay_ms,
        _ => 0,
    }
}

/// 本地桩服务：按路径精确匹配路由。
fn spawn_stub(routes: Vec<(&'static str, Route)>) -> String {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind stub");
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut s = match stream {
                Ok(s) => s,
                Err(_) => break,
            };
            let routes = routes.clone();
            std::thread::spawn(move || {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 8192];
                loop {
                    match s.read(&mut chunk) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            buf.extend_from_slice(&chunk[..n]);
                            if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                                break;
                            }
                        }
                    }
                }
                let head = String::from_utf8_lossy(&buf).to_string();
                let path = head
                    .split_whitespace()
                    .nth(1)
                    .unwrap_or("/")
                    .split('?')
                    .next()
                    .unwrap_or("/")
                    .to_string();
                let route = routes.iter().find(|(p, _)| *p == path).map(|(_, r)| r.clone());
                let (status, content_type, body, extra_headers) = match &route {
                    Some(r) => render_route(r),
                    None => ("404 Not Found", "text/plain", b"not found".to_vec(), Vec::new()),
                };
                if let Some(r) = &route {
                    let d = route_delay(r);
                    if d > 0 {
                        std::thread::sleep(Duration::from_millis(d));
                    }
                }
                let default_cl = format!("content-length: {}", body.len());
                let mut header_block = String::new();
                let mut has_cl = false;
                for h in &extra_headers {
                    if h.to_ascii_lowercase().starts_with("content-length:") {
                        has_cl = true;
                    }
                    header_block.push_str(&format!("{}\r\n", h));
                }
                if !has_cl {
                    header_block.push_str(&default_cl);
                    header_block.push_str("\r\n");
                }
                let head = format!(
                    "HTTP/1.1 {}\r\ncontent-type: {}\r\n{}connection: close\r\n\r\n",
                    status, content_type, header_block
                );
                let _ = s.write_all(head.as_bytes());
                let _ = s.write_all(&body);
                let _ = s.flush();
            });
        }
    });
    format!("http://127.0.0.1:{}", port)
}

fn send(probe: &mut Probe, line: &str) {
    let stdin = probe
        .guard
        .child
        .as_mut()
        .unwrap()
        .stdin
        .as_mut()
        .expect("stdin");
    writeln!(stdin, "{}", line).unwrap();
    stdin.flush().unwrap();
}

fn send_id(probe: &mut Probe, id: u64, method: &str, params: &str) {
    send(probe, &format!(r#"{{"id":{},"m":"{}","p":{}}}"#, id, method, params));
}

/// 全部内置源 + 官方的排除列表（测试不触真实网络）。
const EXCLUDE_ALL: &str = r#"["netease","pyncmd","gdmusic","kugou","kuwo","migu"]"#;

/// 假 320kbps MP3 帧头（probe.rs 码率表：0xFF 0xFB 0xE0 → MPEG1 L3 320k）。
const MP3_320_HEAD: &[u8] = b"ID3\x04\x00\x00\x00\x00\x00\x00\xff\xfb\xe0\x00\x55\x55";
/// 假 FLAC 头（fLaC 魔数 → 999kbps 无损信号）。
const FLAC_HEAD: &[u8] = b"fLaC\x00\x00\x00\x22\x12\x00\x12\x00";

/// 赵雷《彩虹下面》协议参数（282880ms 单曲版全长）。
const SONG: &str = r#"{"song":{"id":1295824647,"name":"彩虹下面","artists":[{"id":1,"name":"赵雷"}],"album":{"id":0,"name":"无法长大"},"durationMs":282880}}"#;

fn meting_entry(id: &str, base: &str, extra: &str) -> String {
    format!(
        r#"{{"id":"{}","name":"{}","protocol":"meting","baseUrl":"{}","server":"netease","capabilities":{{"search":true,"resolve":true,"download":true}}{}}}"#,
        id, id, base, extra
    )
}

/// 无损（FLAC，慢源）胜过先返回的 320k MP3；候选附带可核验格式/音质。
#[test]
fn best_picks_verified_lossless_over_first_returned_320k() {
    let audio = spawn_stub(vec![
        ("/mp3", Route::mp3(11_315_840)),
        ("/flac", Route::flac(30_000_000)),
    ]);
    // 快源：立刻返回 320k MP3 地址。
    let fast = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/mp3","br":320,"size":11315840}}]"#, audio).into_boxed_str(),
        )),
    )]);
    // 慢源：延迟 1200ms 才返回 FLAC 地址（模拟先到 320k、后到无损）。
    let slow = spawn_stub(vec![(
        "/resolve",
        Route::DelayedJson {
            body: Box::leak(
                format!(r#"[{{"url":"{}/flac","br":999,"size":30000000}}]"#, audio).into_boxed_str(),
            ),
            delay_ms: 1200,
        },
    )]);

    let entry_mp3 = meting_entry("fixture-mp3", &format!("{}/resolve", fast), "");
    let entry_flac = meting_entry("fixture-flac", &format!("{}/resolve", slow), "");
    let mut probe = spawn_bridge("best-lossless", &[]);
    send_id(&mut probe, 1, "src.customSources.add", &entry_mp3);
    let out = probe.wait_for("\"id\":1", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "add mp3：{}", out);
    send_id(&mut probe, 2, "src.customSources.add", &entry_flac);
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "add flac：{}", out);

    send(
        &mut probe,
        &format!(
            r#"{{"id":3,"m":"src.resolve","p":{{"bestAvailable":true,"excludeSources":{},"song":{{"id":1295824647,"name":"彩虹下面","artists":[{{"id":1,"name":"赵雷"}}],"album":{{"id":0,"name":"无法长大"}},"durationMs":282880}}}}}}"#
        , EXCLUDE_ALL),
    );
    let out = probe.wait_for("\"id\":3", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "必须成功：{}", out);
    assert!(
        out.contains("\"source\":\"fixture-flac\""),
        "无损必须胜过先返回的 320k：{}",
        out
    );
    assert!(out.contains("\"format\":\"flac\""), "格式：{}", out);
    assert!(out.contains("\"br\":999000"), "实测码率：{}", out);
    // 候选清单附带真实可核验信息（稳定 source id 供 excludeSources 回传）。
    assert!(out.contains("\"source\":\"fixture-mp3\""), "候选清单：{}", out);
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// excludeSources 回传稳定 source id 后，该源不再参与解析。
#[test]
fn best_exclude_sources_uses_stable_ids() {
    let audio = spawn_stub(vec![("/mp3", Route::mp3(11_315_840))]);
    let mp3 = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/mp3","br":320,"size":11315840}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let mut probe = spawn_bridge("best-exclude", &[]);
    let entry = meting_entry("fixture-mp3", &format!("{}/resolve", mp3), "");
    send_id(&mut probe, 1, "src.customSources.add", &entry);
    probe.wait_for("\"id\":1", TIMEOUT);

    // 第一次解析拿到稳定 source id。
    send(
        &mut probe,
        &format!(
            r#"{{"id":2,"m":"src.resolve","p":{{"bestAvailable":true,"excludeSources":{},"song":{{"id":1295824647,"name":"彩虹下面","artists":[{{"id":1,"name":"赵雷"}}],"album":{{"id":0,"name":"无法长大"}},"durationMs":282880}}}}}}"#
        , EXCLUDE_ALL),
    );
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    assert!(out.contains("\"source\":\"fixture-mp3\""), "首次解析：{}", out);

    // 模拟播放失败：回传 excludeSources=[fixture-mp3] → 无候选可用（明确报错）。
    send(
        &mut probe,
        r#"{"id":3,"m":"src.resolve","p":{"bestAvailable":true,"excludeSources":["netease","pyncmd","gdmusic","kugou","kuwo","migu","fixture-mp3"],"song":{"id":1295824647,"name":"彩虹下面","artists":[{"id":1,"name":"赵雷"}],"album":{"id":0,"name":"无法长大"},"durationMs":282880}}}"#,
    );
    let out = probe.wait_for("\"id\":3", TIMEOUT);
    assert!(out.contains("\"ok\":false"), "排除后必须失败：{}", out);
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// 坏链与探测超时不阻断其它候选。
#[test]
fn best_bad_link_and_probe_timeout_do_not_block() {
    let audio = spawn_stub(vec![
        ("/good", Route::mp3(11_315_840)),
        ("/hang", Route::delayed_mp3(11_315_840, 8_000)),
    ]);
    let bad = spawn_stub(vec![(
        "/resolve",
        Route::json(r#"{"url":"http://127.0.0.1:1/dead.mp3","br":320}"#),
    )]);
    let hanging = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/hang","br":320}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let good = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/good","br":320,"size":11315840}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let mut probe = spawn_bridge("best-resilience", &[]);
    for (n, entry) in [
        meting_entry("fixture-bad", &format!("{}/resolve", bad), ""),
        meting_entry("fixture-hang", &format!("{}/resolve", hanging), ""),
        meting_entry("fixture-good", &format!("{}/resolve", good), ""),
    ]
    .iter()
    .enumerate()
    {
        send_id(&mut probe, 1 + n as u64, "src.customSources.add", entry);
        let out = probe.wait_for(&format!("\"id\":{}", 1 + n), TIMEOUT);
        assert!(out.contains("\"ok\":true"), "add {}：{}", n, out);
    }
    let start = Instant::now();
    send(
        &mut probe,
        &format!(
            r#"{{"id":9,"m":"src.resolve","p":{{"bestAvailable":true,"excludeSources":{},"song":{{"id":1295824647,"name":"彩虹下面","artists":[{{"id":1,"name":"赵雷"}}],"album":{{"id":0,"name":"无法长大"}},"durationMs":282880}}}}}}"#
        , EXCLUDE_ALL),
    );
    let out = probe.wait_for("\"id\":9", TIMEOUT);
    let elapsed = start.elapsed();
    assert!(out.contains("\"ok\":true"), "好候选必须胜出：{}", out);
    assert!(
        out.contains("\"source\":\"fixture-good\""),
        "应选完好源：{}",
        out
    );
    assert!(
        elapsed < Duration::from_secs(20),
        "坏链/超时不应无限阻塞：{:?}",
        elapsed
    );
    send_id(&mut probe, 99, "app.shutdown", "{}");
}

/// 试听片段（估算时长明显短于曲目）被丢弃，完整录音胜出。
#[test]
fn best_discards_preview_recording() {
    let audio = spawn_stub(vec![
        // 1MB @320k ≈ 26s，对 282.88s 的歌是试听片段。
        ("/preview", Route::mp3(1_000_000)),
        ("/full", Route::mp3(11_315_840)),
    ]);
    let preview = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/preview","br":320,"size":1000000}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let full = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/full","br":320,"size":11315840}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let mut probe = spawn_bridge("best-preview", &[]);
    for (n, entry) in [
        meting_entry("fixture-preview", &format!("{}/resolve", preview), ""),
        meting_entry("fixture-full", &format!("{}/resolve", full), ""),
    ]
    .iter()
    .enumerate()
    {
        send_id(&mut probe, 1 + n as u64, "src.customSources.add", entry);
        let out = probe.wait_for(&format!("\"id\":{}", 1 + n), TIMEOUT);
        assert!(out.contains("\"ok\":true"), "add {}：{}", n, out);
    }
    send(
        &mut probe,
        &format!(
            r#"{{"id":9,"m":"src.resolve","p":{{"bestAvailable":true,"excludeSources":{},"song":{{"id":1295824647,"name":"彩虹下面","artists":[{{"id":1,"name":"赵雷"}}],"album":{{"id":0,"name":"无法长大"}},"durationMs":282880}}}}}}"#
        , EXCLUDE_ALL),
    );
    let out = probe.wait_for("\"id\":9", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "必须成功：{}", out);
    assert!(
        out.contains("\"source\":\"fixture-full\""),
        "试听片段必须被丢弃：{}",
        out
    );
    send_id(&mut probe, 99, "app.shutdown", "{}");
}

/// 官方阶梯：试听（free_trial）降级下一档；source 稳定为 `netease`。
#[test]
fn best_official_free_trial_falls_back_with_stable_source() {
    let audio = spawn_stub(vec![("/official.mp3", Route::mp3(11_315_840))]);
    let trial = r#"{"data":[{"id":1295824647,"url":"http://127.0.0.1:1/trial.mp3","br":128000,"size":4525120,"freeTrialInfo":"trial"}],"code":200}"#;
    let full = format!(
        r#"{{"data":[{{"id":1295824647,"url":"{}/official.mp3","br":320000,"size":11315840}}],"code":200}}"#,
        audio
    );
    let counter = Arc::new(AtomicUsize::new(0));
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    {
        let counter = Arc::clone(&counter);
        let full = full.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let mut s = match stream {
                    Ok(s) => s,
                    Err(_) => break,
                };
                let counter = Arc::clone(&counter);
                let full = full.clone();
                std::thread::spawn(move || {
                    let mut buf = Vec::new();
                    let mut chunk = [0u8; 8192];
                    loop {
                        match s.read(&mut chunk) {
                            Ok(0) | Err(_) => break,
                            Ok(n) => {
                                buf.extend_from_slice(&chunk[..n]);
                                if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                                    break;
                                }
                            }
                        }
                    }
                    let n = counter.fetch_add(1, Ordering::SeqCst);
                    let body = if n == 0 { trial.to_string() } else { full };
                    let head = format!(
                        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = s.write_all(head.as_bytes());
                    let _ = s.write_all(body.as_bytes());
                    let _ = s.flush();
                });
            }
        });
    }
    let eapi = format!("http://127.0.0.1:{}", port);
    let mut probe = spawn_bridge(
        "best-official",
        &[
            ("ALGER_NETEASE_EAPI_DOMAIN", eapi.as_str()),
            ("ALGER_NETEASE_EAPI_DOMAIN_PC", eapi.as_str()),
        ],
    );
    // 第一次请求返回试听（freeTrial），阶梯应降级到下一档拿到完整地址。
    send(
        &mut probe,
        &format!(
            r#"{{"id":1,"m":"src.resolve","p":{{"bestAvailable":true,"excludeSources":["pyncmd","gdmusic","kugou","kuwo","migu"],"song":{{"id":1295824647,"name":"彩虹下面","artists":[{{"id":1,"name":"赵雷"}}],"album":{{"id":0,"name":"无法长大"}},"durationMs":282880}}}}}}"#
        ),
    );
    let out = probe.wait_for("\"id\":1", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "官方回退必须成功：{}", out);
    assert!(
        out.contains("\"source\":\"netease\""),
        "source 必须稳定为 netease：{}",
        out
    );
    assert!(out.contains("\"thirdParty\":false"), "官方标记：{}", out);
    assert!(out.contains("official.mp3"), "应拿到第二档地址：{}", out);
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// 下载（bestAvailable=Download）：候选可保存；失败后 dl.retry 重新解析并重下成功。
#[test]
fn dl_enqueue_and_retry_best_available() {
    let dl_dir = fixture_dir().join("dl-enqueue");
    std::fs::create_dir_all(&dl_dir).ok();
    // 计数路由：命中 1（解析探测）与 2（首次下载）→ 截断（探测只读前 8KB
    // 不受影响，下载读到 EOF 失败）；命中 3（重试的解析探测）起 → 完整。
    let counter = Arc::new(AtomicUsize::new(0));
    let truncated_body: &'static [u8] = Box::leak(
        [MP3_320_HEAD, &vec![0u8; 9_000 - MP3_320_HEAD.len()]]
            .concat()
            .into_boxed_slice(),
    );
    let audio = spawn_stub(vec![(
        "/full.mp3",
        Route::Counted {
            counter: Arc::clone(&counter),
            responses: vec![
                Route::TruncatedAudio {
                    content_type: "audio/mpeg",
                    body: truncated_body,
                    claimed: 11_315_840,
                },
                Route::TruncatedAudio {
                    content_type: "audio/mpeg",
                    body: truncated_body,
                    claimed: 11_315_840,
                },
                Route::Audio {
                    content_type: "audio/mpeg",
                    body: MP3_320_HEAD,
                    range_total: 0,
                    delay_ms: 0,
                },
            ],
        },
    )]);
    let src = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/full.mp3","br":320,"size":11315840}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let mut probe = spawn_bridge("dl-best", &[]);
    // dl.retry 固定回落到会话下载目录：把它指进夹具，测试不触真实目录。
    send_id(
        &mut probe,
        0,
        "session.updateSettings",
        &format!(r#"{{"downloadDir":"{}"}}"#, dl_dir.display()),
    );
    let out = probe.wait_for("\"id\":0", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "set downloadDir：{}", out);
    let params = format!(
        r#"{{"bestAvailable":true,"excludeSources":{},"dir":"{}","targets":[],"song":{{"id":1295824647,"name":"彩虹下面","artists":[{{"id":1,"name":"赵雷"}}],"album":{{"id":0,"name":"无法长大"}},"durationMs":282880}}}}"#,
        EXCLUDE_ALL,
        dl_dir.display()
    );
    let endpoint = format!("{}/resolve", src);
    let stream_only = meting_entry("fixture-stream-only", &endpoint, "")
        .replace("\"download\":true", "\"download\":false");
    send_id(&mut probe, 10, "src.customSources.add", &stream_only);
    let out = probe.wait_for("\"id\":10", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "add stream-only source: {}", out);
    send_id(&mut probe, 11, "dl.enqueue", &params);
    let out = probe.wait_for("\"id\":11", TIMEOUT);
    assert!(
        out.contains("\"ok\":false"),
        "stream-only source returned a download: {}",
        out
    );
    assert_eq!(counter.load(Ordering::Relaxed), 0);

    let entry = meting_entry("fixture-dl", &endpoint, "");
    send_id(&mut probe, 1, "src.customSources.add", &entry);
    let out = probe.wait_for("\"id\":1", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "add：{}", out);

    send_id(&mut probe, 2, "dl.enqueue", &params);
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "enqueue：{}", out);
    // 首次下载被截断 → 任务失败（不存在的假大小）。
    let out = probe.wait_for("\"status\":\"failed\"", TIMEOUT);
    assert!(out.contains("\"status\":\"failed\""), "首次下载应失败：{}", out);

    // dl.retry（bestAvailable）：重新解析（命中 3=完整探测）并重下（命中 4=完整）。
    send_id(
        &mut probe,
        3,
        "dl.retry",
        &format!(r#"{{"id":1295824647,"bestAvailable":true,"excludeSources":{}}}"#, EXCLUDE_ALL),
    );
    let out = probe.wait_for("\"id\":3", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "retry：{}", out);
    assert!(
        out.contains("\"recovered\":false") && out.contains("\"queued\":true"),
        "digest/大小不符必须重新解析下载：{}",
        out
    );
    let out = probe.wait_for("\"status\":\"done\"", TIMEOUT);
    assert!(out.contains("\"status\":\"done\""), "重试应完成：{}", out);
    send_id(&mut probe, 4, "dl.list", "{}");
    let listed = probe.wait_for("\"id\":4", TIMEOUT);
    let files: Vec<String> = std::fs::read_dir(&dl_dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .map(|e| e.file_name().to_string_lossy().to_string())
        .collect();
    let restored = std::fs::read_dir(&dl_dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .any(|e| {
            e.file_name().to_string_lossy().ends_with(".mp3")
                && std::fs::read(e.path())
                    .map(|b| b == MP3_320_HEAD)
                    .unwrap_or(false)
        });
    assert!(
        restored,
        "重试后应重新下载真实字节；目录={:?}；retry/list={}",
        files,
        listed
    );
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// 动态音源 CRUD：添加（敏感头不回显）/ 启停 / 去重拒绝 / 删除 / 回退。
#[test]
fn custom_sources_crud_and_header_masking() {
    let mut probe = spawn_bridge("custom-crud", &[]);
    let entry = meting_entry(
        "crud-a",
        "https://meting.example.com/",
        r#","headers":{"Authorization":"Bearer secret-token"}"#,
    );
    send_id(&mut probe, 1, "src.customSources.add", &entry);
    let out = probe.wait_for("\"id\":1", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "add：{}", out);
    assert!(
        !out.contains("secret-token"),
        "响应不得回显敏感头值：{}",
        out
    );

    send_id(&mut probe, 2, "src.customSources.list", "{}");
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    assert!(out.contains("\"id\":\"crud-a\""), "list：{}", out);
    assert!(out.contains("Authorization"), "应回显头名称：{}", out);
    assert!(!out.contains("secret-token"), "list 不得含头值：{}", out);

    // 重复 id 拒绝。
    send_id(&mut probe, 3, "src.customSources.add", &entry);
    let out = probe.wait_for("\"id\":3", TIMEOUT);
    assert!(out.contains("\"ok\":false"), "重复 id 必须拒绝：{}", out);

    // 启停。
    send_id(&mut probe, 4, "src.customSources.setEnabled", r#"{"id":"crud-a","enabled":false}"#);
    let out = probe.wait_for("\"id\":4", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "setEnabled：{}", out);
    send_id(&mut probe, 5, "src.customSources.list", "{}");
    let out = probe.wait_for("\"id\":5", TIMEOUT);
    assert!(out.contains("\"enabled\":false"), "停用应生效：{}", out);

    // 再加一个、删除、回退恢复。
    let entry_b = meting_entry("crud-b", "https://meting-b.example.com/", "");
    send_id(&mut probe, 6, "src.customSources.add", &entry_b);
    probe.wait_for("\"id\":6", TIMEOUT);
    send_id(&mut probe, 7, "src.customSources.remove", r#"{"id":"crud-b"}"#);
    let out = probe.wait_for("\"id\":7", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "remove：{}", out);
    send_id(&mut probe, 8, "src.customSources.rollback", "{}");
    let out = probe.wait_for("\"id\":8", TIMEOUT);
    assert!(out.contains("\"rolledBack\":true"), "rollback：{}", out);
    assert!(out.contains("crud-b"), "回退应恢复被删音源：{}", out);
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// manifest 刷新：合法替换、损坏保留现配置。
#[test]
fn custom_sources_refresh_and_corrupt_manifest() {
    let manifest = spawn_stub(vec![(
        "/manifest",
        Route::json(
            r#"{"version":1,"sources":[{"id":"manifest-a","name":"Manifest A","protocol":"meting","baseUrl":"https://manifest.example.com/","server":"netease","capabilities":{"search":false,"resolve":true,"download":true}}]}"#,
        ),
    )]);
    let bad = spawn_stub(vec![("/manifest", Route::json("{not valid json"))]);
    let mut probe = spawn_bridge("custom-refresh", &[]);
    let entry = meting_entry("local-a", "https://local.example.com/", "");
    send_id(&mut probe, 1, "src.customSources.add", &entry);
    probe.wait_for("\"id\":1", TIMEOUT);

    send_id(
        &mut probe,
        2,
        "src.customSources.refresh",
        &format!(r#"{{"url":"{}/manifest"}}"#, manifest),
    );
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    assert!(out.contains("\"refreshed\":true"), "refresh：{}", out);
    send_id(&mut probe, 3, "src.customSources.list", "{}");
    let out = probe.wait_for("\"id\":3", TIMEOUT);
    assert!(out.contains("manifest-a"), "刷新后应含 manifest 音源：{}", out);

    // 损坏 manifest：报错且现配置不变。
    send_id(
        &mut probe,
        4,
        "src.customSources.refresh",
        &format!(r#"{{"url":"{}/manifest"}}"#, bad),
    );
    let out = probe.wait_for("\"id\":4", TIMEOUT);
    assert!(out.contains("\"ok\":false"), "损坏 manifest 必须失败：{}", out);
    send_id(&mut probe, 5, "src.customSources.list", "{}");
    let out = probe.wait_for("\"id\":5", TIMEOUT);
    assert!(out.contains("manifest-a"), "失败后现配置必须保留：{}", out);
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// verify：对指定音源实测解析 + 探测，返回可核验结果。
#[test]
fn custom_sources_verify_against_stub() {
    let audio = spawn_stub(vec![("/v.mp3", Route::mp3(11_315_840))]);
    let src = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/v.mp3","br":320}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let mut probe = spawn_bridge("custom-verify", &[]);
    let entry = meting_entry("verify-a", &format!("{}/resolve", src), "");
    send_id(&mut probe, 1, "src.customSources.add", &entry);
    probe.wait_for("\"id\":1", TIMEOUT);

    send_id(&mut probe, 2, "src.customSources.verify", r#"{"id":"verify-a"}"#);
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    assert!(out.contains("\"ok\":true"), "verify：{}", out);
    assert!(out.contains("\"br\":320000"), "实测码率：{}", out);
    assert!(out.contains("\"format\":\"mp3\""), "实测格式：{}", out);
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

/// pyncmd 12s 级超时（桩延迟 9s > 8s 限时）不阻断其它候选。
#[test]
fn best_pyncmd_timeout_does_not_block() {
    let audio = spawn_stub(vec![("/good.mp3", Route::mp3(11_315_840))]);
    // GD 桩：任何请求延迟 9 秒（模拟 pyncmd 偶发 12s 超时）。
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let mut s = match stream {
                Ok(s) => s,
                Err(_) => break,
            };
            std::thread::spawn(move || {
                let mut buf = Vec::new();
                let mut chunk = [0u8; 8192];
                loop {
                    match s.read(&mut chunk) {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            buf.extend_from_slice(&chunk[..n]);
                            if buf.windows(4).any(|w| w == b"\r\n\r\n") {
                                break;
                            }
                        }
                    }
                }
                std::thread::sleep(Duration::from_millis(9_000));
                let body = br#"{"url":"http://127.0.0.1:1/late.mp3","br":320}"#;
                let head = format!(
                    "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                    body.len()
                );
                let _ = s.write_all(head.as_bytes());
                let _ = s.write_all(body);
                let _ = s.flush();
            });
        }
    });
    let gd_base = format!("http://127.0.0.1:{}", port);

    let good_src = spawn_stub(vec![(
        "/resolve",
        Route::json(Box::leak(
            format!(r#"[{{"url":"{}/good.mp3","br":320,"size":11315840}}]"#, audio).into_boxed_str(),
        )),
    )]);
    let mut probe = spawn_bridge(
        "best-pyncmd-timeout",
        &[("ALGER_GDSTUDIO_API_BASE", gd_base.as_str())],
    );
    let entry = meting_entry("fixture-good", &format!("{}/resolve", good_src), "");
    send_id(&mut probe, 1, "src.customSources.add", &entry);
    probe.wait_for("\"id\":1", TIMEOUT);

    let start = Instant::now();
    send(
        &mut probe,
        r#"{"id":2,"m":"src.resolve","p":{"bestAvailable":true,"excludeSources":["netease","gdmusic","kugou","kuwo","migu"],"song":{"id":1295824647,"name":"彩虹下面","artists":[{"id":1,"name":"赵雷"}],"album":{"id":0,"name":"无法长大"},"durationMs":282880}}}"#,
    );
    let out = probe.wait_for("\"id\":2", TIMEOUT);
    let elapsed = start.elapsed();
    assert!(out.contains("\"ok\":true"), "其它候选必须胜出：{}", out);
    assert!(
        out.contains("\"source\":\"fixture-good\""),
        "pyncmd 超时时应选完好源：{}",
        out
    );
    assert!(
        elapsed < Duration::from_secs(20),
        "pyncmd 超时不得拖死整体：{:?}",
        elapsed
    );
    send_id(&mut probe, 9, "app.shutdown", "{}");
}

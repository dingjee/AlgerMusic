//! 封面纵切回归：**嵌入 / 保留 / 失败不破坏音频 / 断点恢复**。
//!
//! 覆盖：
//! - 真实容器（MP3 合成夹具；FLAC / M4A 用 ffmpeg 夹具）**读回内嵌封面**；
//! - **原有封面不被覆盖**（已有有效封面 → 保留）；
//! - **坏图 / 非图片 / 不支持的容器** → 报错且 **原文件字节不变**；
//! - 下载队列：封面在 **落位与哈希之前** 嵌入 → 落位文件的大小与摘要
//!   都与磁盘上的文件一致（断点恢复可认 done）；
//! - 封面拿不到（坏图 / 404）→ **音频照常交付**（可播放、状态 done）。
//!
//! 全部用 **本地夹具 + 本地 HTTP 服务器**，不依赖真实账号或线上可用性。

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use alger_core::artwork::{self, CoverRequest, EmbedOutcome, ImageKind};
use alger_core::dlq::{DlEnqueueOptions, DlQueue, DlTask};
use alger_core::tags;

// ---------------------------------------------------------------- 夹具工具

/// 可辨认的伪 PNG（**内容签名合法**，但不是可解码图片）。
///
/// 标签内核只按签名写入，不解码图片内容 —— 读回时按字节比对即可。
const PNG_BYTES: &[u8] = &[
    0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0xDE, b'A', b'D', 0xBE, b'E', b'F', 1, 2, 3, 4,
    5, 6, 7, 8,
];

/// 另一张「图」（用于验证 **原有封面不被覆盖**）。
const PNG_BYTES_OTHER: &[u8] = &[
    0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0x11, b'B', b'E', 0xBA, b'E', b'F', 0x99, 5, 6, 7,
    8, 9,
];

fn work_dir(name: &str) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../.artifacts/fixtures")
        .join(format!("artwork-{}", name));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// 合成一个 **最小可解析的 MP3**（ID3v2 头 + 若干 MPEG-1 Layer III 帧）。
///
/// 不依赖 ffmpeg：封面回归必须在任何机器上都跑得起来。
fn synth_mp3(path: &Path, frames: usize) {
    // MPEG-1 Layer III / 128 kbps / 44.1 kHz / 联合立体声 → 帧长 417 字节
    const FRAME_HEADER: [u8; 4] = [0xFF, 0xFB, 0x90, 0x00];
    const FRAME_LEN: usize = 417;
    let mut bytes: Vec<u8> = Vec::with_capacity(frames * FRAME_LEN);
    for _ in 0..frames {
        bytes.extend_from_slice(&FRAME_HEADER);
        bytes.resize(bytes.len() + (FRAME_LEN - FRAME_HEADER.len()), 0);
    }
    std::fs::write(path, &bytes).unwrap();
}

/// ffmpeg 夹具（缺失时跳过；`REQUIRE_FFMPEG=1` 时直接失败）。
fn ffmpeg_fixture(dir: &Path, ext: &str, codec: &[&str]) -> Option<PathBuf> {
    let candidates = [
        "ffmpeg",
        "/opt/homebrew/bin/ffmpeg",
        "/usr/local/bin/ffmpeg",
    ]
    .iter()
    .map(PathBuf::from)
    .find(|p| p.exists() && p.is_file());
    let ffmpeg = match candidates {
        Some(f) => f,
        None => {
            if std::env::var_os("REQUIRE_FFMPEG").is_some() {
                panic!("REQUIRE_FFMPEG=1：本机没有 ffmpeg");
            }
            eprintln!("SKIP: 本机没有 ffmpeg —— {} 夹具未执行（不计为通过）", ext);
            return None;
        }
    };
    let path = dir.join(format!("fixture.{}", ext));
    let status = std::process::Command::new(&ffmpeg)
        .args(["-y", "-f", "lavfi", "-i", "sine=frequency=440:duration=0.5"])
        .args(codec)
        .arg(&path)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .expect("ffmpeg 启动失败");
    assert!(status.success(), "ffmpeg 生成 {} 夹具失败", ext);
    Some(path)
}

// ------------------------------------------------------------ 本地 HTTP 夹具

/// 极简 HTTP 服务器：按路径返回固定字节。
///
/// - `/audio.mp3` → 音频夹具；
/// - `/cover.png` → 伪 PNG；
/// - `/bad.png` → 非图片内容；
/// - `/missing.png` → 404。
struct LocalServer {
    port: u16,
    hits: Arc<AtomicUsize>,
}

impl LocalServer {
    fn start(audio: Vec<u8>) -> LocalServer {
        let hits = Arc::new(AtomicUsize::new(0));
        let hits2 = Arc::clone(&hits);
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let audio = Arc::new(audio);
        std::thread::spawn(move || {
            for stream in listener.incoming() {
                let mut s = match stream {
                    Ok(s) => s,
                    Err(_) => continue,
                };
                hits2.fetch_add(1, Ordering::SeqCst);
                let mut buf = [0u8; 2048];
                let _ = s.read(&mut buf);
                let request = String::from_utf8_lossy(&buf).to_string();
                let (head, body): (&str, &[u8]) = if request.starts_with("GET /cover.png") {
                    ("HTTP/1.1 200 OK\r\ncontent-type: image/png\r\nconnection: close\r\n\r\n", PNG_BYTES)
                } else if request.starts_with("GET /bad.png") {
                    ("HTTP/1.1 200 OK\r\ncontent-type: image/png\r\nconnection: close\r\n\r\n", b"<html>not an image</html>")
                } else if request.starts_with("GET /missing.png") {
                    ("HTTP/1.1 404 Not Found\r\nconnection: close\r\n\r\n", b"")
                } else {
                    ("HTTP/1.1 200 OK\r\ncontent-type: audio/mpeg\r\nconnection: close\r\n\r\n", &audio)
                };
                let _ = s.write_all(head.as_bytes());
                let _ = s.write_all(body);
                let _ = s.flush();
            }
        });
        LocalServer { port, hits }
    }

    fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{}", self.port, path)
    }
}

// ------------------------------------------------------------------ 测试

#[test]
fn embeds_cover_into_mp3_and_reads_it_back() {
    let dir = work_dir("embed-mp3");
    let path = dir.join("song.mp3");
    synth_mp3(&path, 40);

    let outcome = artwork::embed_artwork_if_absent(&path, PNG_BYTES).unwrap();
    assert_eq!(outcome, EmbedOutcome::Embedded);

    // 读回：内嵌封面与写入的字节一致。
    let b64 = tags::artwork_base64(&path).unwrap();
    let decoded = base64_decode(&b64);
    assert_eq!(decoded, PNG_BYTES.to_vec(), "读回的封面必须与写入一致");

    // 音频流未被破坏：容器类型与时长不变（标签内核自带校验，
    // 这里再确认一次「文件仍可解析」）。
    let meta = tags::read_meta(&path).unwrap();
    assert!(meta.has_artwork);
    assert_eq!(meta.format, "mp3");
}

#[test]
fn existing_cover_is_kept_not_overwritten() {
    let dir = work_dir("keep-existing");
    let path = dir.join("song.mp3");
    synth_mp3(&path, 40);

    // 先写入一张封面。
    let first = artwork::embed_artwork_if_absent(&path, PNG_BYTES).unwrap();
    assert_eq!(first, EmbedOutcome::Embedded);

    // 再嵌另一张 → **保留原有**，不得覆盖。
    let second = artwork::embed_artwork_if_absent(&path, PNG_BYTES_OTHER).unwrap();
    assert_eq!(second, EmbedOutcome::KeptExisting);

    let decoded = base64_decode(&tags::artwork_base64(&path).unwrap());
    assert_eq!(decoded, PNG_BYTES.to_vec(), "原有封面不得被覆盖");
}

#[test]
fn bad_image_does_not_touch_the_audio() {
    let dir = work_dir("bad-image");
    let path = dir.join("song.mp3");
    synth_mp3(&path, 40);
    let before = std::fs::read(&path).unwrap();

    let err = artwork::embed_artwork_if_absent(&path, b"<html>not an image</html>").unwrap_err();
    assert!(matches!(err, tags::TagError::Artwork(_)));
    assert_eq!(std::fs::read(&path).unwrap(), before, "坏图不得改动原文件");

    // 超限也必须拒绝，且不改动文件。
    let mut huge: Vec<u8> = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A];
    huge.resize(4 * 1024 * 1024 + 1, 0u8);
    let err = artwork::embed_artwork_if_absent(&path, &huge).unwrap_err();
    assert!(matches!(err, tags::TagError::Artwork(_)));
    assert_eq!(std::fs::read(&path).unwrap(), before, "超限封面不得改动原文件");
}

#[test]
fn unsupported_container_reports_error_without_touching_file() {
    let dir = work_dir("unsupported");
    let path = dir.join("song.mp3");
    // 不是音频的文件（内容签名也不是音频）→ 标签内核读不出来。
    std::fs::write(&path, b"this is not audio at all").unwrap();
    let before = std::fs::read(&path).unwrap();

    let err = artwork::embed_artwork_if_absent(&path, PNG_BYTES).unwrap_err();
    assert!(
        !matches!(err, tags::TagError::Verify { .. }),
        "不支持的容器必须明确报错"
    );
    assert_eq!(std::fs::read(&path).unwrap(), before, "不支持的容器不得改动原文件");
}

#[test]
fn flac_and_m4a_fixtures_round_trip_when_ffmpeg_present() {
    let dir = work_dir("formats");
    for (ext, codec) in [
        ("flac", &["-c:a", "flac"][..]),
        ("m4a", &["-c:a", "aac"][..]),
    ] {
        let path = match ffmpeg_fixture(&dir, ext, codec) {
            Some(p) => p,
            None => continue,
        };
        let outcome = artwork::embed_artwork_if_absent(&path, PNG_BYTES).unwrap();
        assert_eq!(outcome, EmbedOutcome::Embedded, "{} 应当能嵌入封面", ext);
        let decoded = base64_decode(&tags::artwork_base64(&path).unwrap());
        assert_eq!(decoded, PNG_BYTES.to_vec(), "{} 读回的封面不一致", ext);
        // 音频仍在（容器类型不变）。
        let meta = tags::read_meta(&path).unwrap();
        assert!(meta.duration_ms > 0, "{} 的时长必须保留", ext);
    }
}

#[test]
fn queue_embeds_cover_before_publishing_and_hashes_after() {
    let dir = work_dir("queue-embed");
    let queue_dir = dir.join("queue");
    let music_dir = dir.join("music");
    std::fs::create_dir_all(&queue_dir).unwrap();
    std::fs::create_dir_all(&music_dir).unwrap();

    let audio_dir = dir.join("audio");
    std::fs::create_dir_all(&audio_dir).unwrap();
    let audio_path = audio_dir.join("song.mp3");
    synth_mp3(&audio_path, 40);
    let audio = std::fs::read(&audio_path).unwrap();
    let server = LocalServer::start(audio);

    let events: Arc<Mutex<Vec<serde_json::Value>>> = Arc::new(Mutex::new(Vec::new()));
    let sink_events = Arc::clone(&events);
    let queue = Arc::new(
        DlQueue::open(
            &queue_dir,
            Arc::new(move |v| {
                sink_events.lock().unwrap().push(v);
            }),
        )
        .unwrap(),
    );

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        queue
            .enqueue_with_options(
                42,
                "测试曲目",
                "测试艺人",
                "测试专辑",
                1000,
                &server.url("/audio.mp3"),
                &music_dir,
                None,
                vec![],
                DlEnqueueOptions {
                    artwork: Some(CoverRequest {
                        url: Some(server.url("/cover.png")),
                        album_id: Some(7),
                    }),
                },
            )
            .unwrap();

        let task = wait_for_status(&queue, 42, "done").await;
        let placed = PathBuf::from(&task.path);
        assert!(placed.exists(), "落位文件必须存在");
        assert!(
            task.artwork_error.is_none(),
            "封面不应失败：{:?}",
            task.artwork_error
        );

        // 封面确实嵌进了 **落位文件**。
        let decoded = base64_decode(&tags::artwork_base64(&placed).unwrap());
        assert_eq!(decoded, PNG_BYTES.to_vec(), "落位文件必须含内嵌封面");

        // 摘要与大小按 **嵌入之后** 的文件算 → 断点恢复能认 done。
        let on_disk = std::fs::metadata(&placed).unwrap().len();
        assert_eq!(task.total, on_disk, "记录的大小必须等于落位文件大小");
        assert_eq!(task.downloaded, on_disk);
        assert!(
            queue.try_complete_from_intent(42).unwrap(),
            "摘要必须与落位文件一致（断点恢复可认 done）"
        );

        // 封面请求被持久化（旧 JSON 也能读：字段有默认值）。
        assert_eq!(task.artwork_album_id, Some(7));
        assert!(task.artwork_url.is_some());
        // 封面确实 **下载过**（不是凭空记录的）。
        assert!(
            server.hits.load(Ordering::SeqCst) >= 2,
            "音频与封面都应各请求一次"
        );
    });
}

#[test]
fn queue_delivers_audio_even_when_cover_is_broken() {
    let dir = work_dir("queue-bad-cover");
    let queue_dir = dir.join("queue");
    let music_dir = dir.join("music");
    std::fs::create_dir_all(&queue_dir).unwrap();
    std::fs::create_dir_all(&music_dir).unwrap();

    let audio_dir = dir.join("audio");
    std::fs::create_dir_all(&audio_dir).unwrap();
    let audio_path = audio_dir.join("song.mp3");
    synth_mp3(&audio_path, 40);
    let audio = std::fs::read(&audio_path).unwrap();
    let server = LocalServer::start(audio);

    let queue = Arc::new(DlQueue::open(&queue_dir, Arc::new(|_| {})).unwrap());
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        queue
            .enqueue_with_options(
                43,
                "测试曲目",
                "测试艺人",
                "测试专辑",
                1000,
                &server.url("/audio.mp3"),
                &music_dir,
                None,
                vec![],
                DlEnqueueOptions {
                    artwork: Some(CoverRequest {
                        url: Some(server.url("/bad.png")),
                        album_id: None,
                    }),
                },
            )
            .unwrap();

        let task = wait_for_status(&queue, 43, "done").await;
        let placed = PathBuf::from(&task.path);
        assert!(placed.exists(), "坏封面时音频仍必须落位");
        // 坏图失败原因可见，但音频照常交付。
        assert!(task.artwork_error.is_some(), "坏封面必须留下失败原因");
        // 音频没有被破坏：仍能解析、时长不变、无内嵌封面。
        let meta = tags::read_meta(&placed).unwrap();
        assert!(meta.duration_ms > 0, "音频时长必须保留");
        assert!(!meta.has_artwork, "坏图不得写进文件");
    });
}

#[test]
fn queue_without_opt_in_keeps_legacy_behaviour() {
    let dir = work_dir("queue-legacy");
    let queue_dir = dir.join("queue");
    let music_dir = dir.join("music");
    std::fs::create_dir_all(&queue_dir).unwrap();
    std::fs::create_dir_all(&music_dir).unwrap();

    let audio_dir = dir.join("audio");
    std::fs::create_dir_all(&audio_dir).unwrap();
    let audio_path = audio_dir.join("song.mp3");
    synth_mp3(&audio_path, 40);
    let audio = std::fs::read(&audio_path).unwrap();
    let server = LocalServer::start(audio);

    let queue = Arc::new(DlQueue::open(&queue_dir, Arc::new(|_| {})).unwrap());
    // **既有 API**（无 opt-in）→ 行为不变：不下载封面、不嵌封面。
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        queue
            .enqueue(
                44,
                "测试曲目",
                "测试艺人",
                "测试专辑",
                1000,
                &server.url("/audio.mp3"),
                &music_dir,
                None,
                vec![],
            )
            .unwrap();

        let task = wait_for_status(&queue, 44, "done").await;
        let placed = PathBuf::from(&task.path);
        assert!(placed.exists());
        assert!(task.artwork_url.is_none(), "未 opt-in 时不得记录封面");
        assert!(task.artwork_album_id.is_none());
        let meta = tags::read_meta(&placed).unwrap();
        assert!(!meta.has_artwork, "未 opt-in 时不得嵌封面");
    });
}

// ------------------------------------------------------------------ 助手

fn base64_decode(text: &str) -> Vec<u8> {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD
        .decode(text.trim())
        .unwrap()
}

async fn wait_for_status(queue: &Arc<DlQueue>, id: i64, want: &str) -> DlTask {
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if let Some(task) = queue.task(id) {
            if task.status == want {
                return task;
            }
            if task.status == "failed" {
                panic!("任务失败：{:?}", task.error);
            }
        }
        assert!(Instant::now() < deadline, "等待 {} 超时", want);
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[test]
fn image_signature_sniffing_rejects_non_images() {
    assert_eq!(ImageKind::sniff(PNG_BYTES), Some(ImageKind::Png));
    assert_eq!(ImageKind::sniff(b"<html>"), None);
    assert_eq!(ImageKind::sniff(b"RIFF____WAVEfmt "), None);
}

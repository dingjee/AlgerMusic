//! Alger 原生桥接 **核心库**。
//!
//! 协议（逐行 JSON，UTF-8）：
//! - 请求：`{"id":1,"m":"net.search","p":{...}}`
//! - 响应：`{"id":1,"ok":true,"r":...}` / `{"id":1,"ok":false,"e":{"code":"...","message":"..."}}`
//! - 事件：`{"ev":"dl","p":{...}}` / `{"ev":"scan","p":{...}}`
//!
//! 两种宿主共用本 crate：
//! - **macOS**：`src/main.rs` 的 stdio 进程（stdin/stdout JSON 行）；
//! - **iOS**：`crates/alger-ffi` 的进程内 C ABI（iOS 禁子进程，同一 dispatch）。
//!
//! 安全约定：
//! - Cookie 只存在于 session.json 与内存；任何响应、事件、日志都不回传 Cookie；
//! - 外发协议行只经 `outbound` 通道（单写者落地：stdio writer 或 FFI 回调）；
//!   诊断日志走 stderr。

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use alger_core::artwork::CoverRequest;
use alger_core::best::{self, Candidate, ResolvePurpose};
use alger_core::custom_source::{
    self, CustomSourceEntry, CustomSourcesStore,
};
use alger_core::dlq::{DlEnqueueOptions, DlQueue, DlTask};
use alger_core::metadata::{
    ArtworkRequest, FingerprintRequest, LookupRequest, MetadataError, MetadataService,
    ReleaseRequest, SearchRequest,
};
use alger_core::netease::client::ApiError;
use alger_core::netease::{CatalogKind, NeteaseClient, Song};
use alger_core::scan::{scan as core_scan, ScanOptions};
use alger_core::session::SessionStore;
use alger_core::sources::{Resolver, SourceContext, SourceKind};
use alger_core::tags::{self, TagPatch};
use serde_json::{json, Value};
use tokio::sync::mpsc;

/// 错误码（Swift 侧按码分流处理）。
#[derive(Debug, Clone)]
pub struct BridgeError {
    pub code: &'static str,
    pub message: String,
}

impl BridgeError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        BridgeError {
            code,
            message: message.into(),
        }
    }
    pub fn into_value(self) -> Value {
        json!({ "code": self.code, "message": self.message })
    }
}

impl From<ApiError> for BridgeError {
    fn from(e: ApiError) -> Self {
        match e {
            ApiError::NeedLogin | ApiError::NotLoggedIn => {
                BridgeError::new("NeedLogin", e.to_string())
            }
            ApiError::Business(_) => BridgeError::new("Business", e.to_string()),
            ApiError::Network(_) => BridgeError::new("Network", e.to_string()),
            ApiError::Decode(_) => BridgeError::new("Decode", e.to_string()),
        }
    }
}

pub type Res = Result<Value, BridgeError>;

/// 桥接核心：会话 / 客户端 / 下载队列 / 元信息服务。
///
/// 由 `Bridge::open` 构造；`dispatch` 处理协议方法。`dlq` 与 `cancel`
/// 供宿主的退出收束使用（bin 的 EOF/shutdown 流程与 FFI 的 shutdown）。
pub struct Bridge {
    session: SessionStore,
    client: Arc<NeteaseClient>,
    resolver: Arc<Resolver>,
    /// 动态音源（数据式 manifest）：持久化在会话目录 `custom-sources.json`，
    /// 与登录设置（session.json）完全独立。
    custom_sources: Arc<CustomSourcesStore>,
    pub dlq: Option<Arc<DlQueue>>,
    /// 在线匹配元信息（MusicBrainz / Cover Art Archive / AcoustID）。
    meta: Arc<MetadataService>,
    outbound: mpsc::UnboundedSender<Value>,
    /// 身份锁：会话持久化提交与客户端 Cookie 切换在同一临界区
    /// （与 Tauri 侧 AppState::commit_identity 同语义，E0 audit）。
    identity: parking_lot::Mutex<()>,
    /// 会话代号：登录 / 退出自增。注销等待期间若代号变化，说明用户已
    /// 重新登录 → 本次注销结论作废，不得清掉新登录（审查 E0-5）。
    session_generation: std::sync::atomic::AtomicU64,
    /// 扫描取消标志。
    pub cancel: Arc<std::sync::atomic::AtomicBool>,
}

impl Bridge {
    /// 打开桥接核心：会话（显式绝对路径或默认）、客户端（恢复 Cookie）、
    /// 下载队列（会话目录/bridge）、元信息服务。
    ///
    /// - `session_path`：显式会话文件路径（**必须绝对**；调用方负责校验，
    ///   见 bin 的 `check_session_path` fail closed 语义）。iOS 侧由 Swift
    ///   传入 App 容器内的绝对路径。
    /// - `outbound`：承载 **所有** 外发协议行（响应与事件），由宿主决定
    ///   落地方式（stdio writer / FFI 回调）。
    pub fn open(session_path: Option<PathBuf>, outbound: mpsc::UnboundedSender<Value>) -> Bridge {
        let session = match session_path {
            Some(p) => {
                if let Some(parent) = p.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                SessionStore::open_at(p)
            }
            None => SessionStore::open(),
        };
        let client = Arc::new(NeteaseClient::new());
        let cookie = session.get().cookie;
        if !cookie.trim().is_empty() {
            client.set_cookie(&cookie);
        }
        let resolver = Arc::new(Resolver::new());

        // 下载队列（目录：会话目录/bridge）
        let session_dir = session.path();
        let session_dir = Path::new(&session_dir)
            .parent()
            .map(|p| p.to_path_buf())
            .unwrap_or_else(|| PathBuf::from("."));
        let dl_dir = session_dir.join("bridge");
        let tx_sink = outbound.clone();
        let sink: alger_core::dlq::EventSink = Arc::new(move |value| {
            let _ = tx_sink.send(value);
        });
        let dlq = match DlQueue::open(&dl_dir, sink) {
            Ok(q) => Some(Arc::new(q)),
            Err(e) => {
                eprintln!("alger-bridge: download queue unavailable: {}", e);
                None
            }
        };
        let custom_sources = Arc::new(CustomSourcesStore::open(
            &session_dir.join("custom-sources.json"),
        ));
        Bridge {
            session,
            client,
            resolver,
            custom_sources,
            dlq,
            meta: Arc::new(MetadataService::new()),
            outbound,
            identity: parking_lot::Mutex::new(()),
            session_generation: std::sync::atomic::AtomicU64::new(0),
            cancel: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        }
    }
}

/// 每个已接受请求 **恰好一个结果** 的去重器：先发为准（正常响应或
/// ShuttingDown 错误 whichever first），迟到的一律丢弃。
pub struct Responder {
    pub tx: mpsc::UnboundedSender<Value>,
    pub answered: Arc<parking_lot::Mutex<std::collections::HashSet<u64>>>,
}

impl Responder {
    pub fn respond(&self, seq: u64, value: Value) {
        if self.answered.lock().insert(seq) {
            let _ = self.tx.send(value);
        }
    }
}

/// 退出时在途请求的明确结果（每个 id 恰好一个，由 Responder 按 seq 去重）。
pub fn shutting_down_response(id: u64) -> Value {
    json!({
        "id": id,
        "ok": false,
        "e": { "code": "ShuttingDown", "message": "应用正在关闭，请求未完成" },
    })
}

fn parse_song(v: &Value) -> Result<Song, BridgeError> {
    alger_core::netease::models::Song::from_value(v)
        .ok_or_else(|| BridgeError::new("Decode", "歌曲对象无效（缺少 id / name）"))
}

fn parse_ctx(song: &Song) -> SourceContext {
    SourceContext::new(
        song.id,
        &song.name,
        &song
            .artists
            .iter()
            .map(|a| a.name.clone())
            .collect::<Vec<_>>(),
        &song.album.name,
        song.duration_ms,
    )
}

/// 解析 **封面嵌入请求**（**显式 opt-in**）。
///
/// - 只有 `embedArtwork: true` 才返回 `Some` —— 不带该参数的调用方
///   （macOS Swift App / Tauri）行为 **完全不变**；
/// - 图片地址优先取显式的 `artworkUrl`，否则退回曲目自带的
///   `album.picUrl`；
/// - 专辑 id 优先取显式的 `albumId`，否则退回曲目自带的 `album.id`。
fn parse_artwork_request(p: &Value, song: &Song) -> Option<CoverRequest> {
    let enabled = p
        .get("embedArtwork")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if !enabled {
        return None;
    }
    let url = p
        .get("artworkUrl")
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(|| {
            let raw = song.album.pic_url.trim();
            if raw.is_empty() {
                None
            } else {
                Some(raw.to_string())
            }
        });
    let album_id = p
        .get("albumId")
        .and_then(|v| v.as_i64())
        .filter(|id| *id > 0)
        .or_else(|| {
            if song.album.id > 0 {
                Some(song.album.id)
            } else {
                None
            }
        });
    if url.is_none() && album_id.is_none() {
        return None;
    }
    Some(CoverRequest { url, album_id })
}

/// 协议方法分发（stdio 进程与 iOS FFI **共用同一实现**）。
pub async fn dispatch(b: &Bridge, method: &str, p: &Value) -> Res {
    match method {
        // ---------- 测试钩子（仅 ALGER_BRIDGE_TEST_HOOKS=1 时启用） ----------
        "test.slow" if std::env::var_os("ALGER_BRIDGE_TEST_HOOKS").is_some() => {
            let ms = p
                .get("ms")
                .and_then(|v| v.as_u64())
                .unwrap_or(0)
                .min(60_000);
            tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
            Ok(json!({ "slept": ms }))
        }
        // 直接用给定 URL 入队（不解析音源）：用于验证 **真实在途 HTTP 下载**
        // 在退出时的收束语义（审查 E1-3）。
        "test.dlEnqueue" if std::env::var_os("ALGER_BRIDGE_TEST_HOOKS").is_some() => {
            let dlq = b
                .dlq
                .as_ref()
                .ok_or_else(|| BridgeError::new("IO", "下载队列不可用"))?;
            let id = p.get("id").and_then(|v| v.as_i64()).unwrap_or(1);
            let url = p
                .get("url")
                .and_then(|v| v.as_str())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 url"))?;
            let dir = p
                .get("dir")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            let targets: Vec<String> = p
                .get("targets")
                .and_then(|t| t.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str())
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();
            dlq.enqueue(
                id,
                "测试",
                "测试",
                "",
                0,
                url,
                Path::new(&dir),
                None,
                targets,
            )
            .map_err(|e| BridgeError::new("IO", e))?;
            Ok(json!({ "queued": true }))
        }

        // ---------- 应用与会话 ----------
        "app.hello" => Ok(json!({
            "protocol": 1,
            "core": env!("CARGO_PKG_VERSION"),
            "platform": "macos",
        })),
        "session.snapshot" => {
            let data = b.session.get();
            Ok(json!({
                "loggedIn": b.client.is_logged_in(),
                "hasCookie": b.client.has_cookie(),
                "account": data.account,
                "quality": data.quality,
                "sources": data.sources,
                "downloadDir": b.session.download_dir(),
                "sessionPath": b.session.path(),
                "loadIssue": b.session.load_issue(),
                "dlq": match b.dlq.as_ref() {
                    Some(q) => json!({
                        "available": true,
                        "loadIssue": q.load_issue(),
                        "lastError": q.last_error(),
                    }),
                    None => json!({ "available": false, "loadIssue": Value::Null, "lastError": Value::Null }),
                },
            }))
        }
        "session.verifyCookie" => {
            let cookie = p
                .get("cookie")
                .and_then(|c| c.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if cookie.is_empty() {
                return Err(BridgeError::new("Business", "请填写 Cookie"));
            }
            if !cookie.contains("MUSIC_U") {
                return Err(BridgeError::new(
                    "Business",
                    "Cookie 中未找到 MUSIC_U，请确认已登录网易云音乐后重新复制",
                ));
            }
            let account = NeteaseClient::verify_account_with(&cookie)
                .await
                .map_err(BridgeError::from)?;
            // 返回账号信息但不落盘；Swift 确认后再调 session.setCookie
            Ok(serde_json::to_value(account).unwrap_or(Value::Null))
        }
        "session.setCookie" => {
            let cookie = p
                .get("cookie")
                .and_then(|c| c.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if cookie.is_empty() {
                return Err(BridgeError::new("Business", "Cookie 为空"));
            }
            // 再次校验（与登录窗口流程一致：校验成功才替换会话）
            let account = NeteaseClient::verify_account_with(&cookie)
                .await
                .map_err(BridgeError::from)?;
            // 共享身份事务（E0 audit）：事务闭包写会话（先落盘后提交），
            // 同一临界区内切客户端 Cookie；落盘失败时客户端保持旧身份。
            let _g = b.identity.lock();
            b.session
                .update(|data| {
                    data.cookie = cookie.clone();
                    data.account = Some(account);
                })
                .map_err(|e| BridgeError::new("IO", e))?;
            b.client.set_cookie(&cookie);
            b.session_generation
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(Value::Bool(true))
        }
        "session.logout" => {
            // E0 audit：捕获发起时的 cookie / 代号；网络注销等待期间用户
            // 可能已重新登录，清理必须按「仍是旧身份」条件执行——stale 时
            // 保留新登录，不得清掉（审查 E0-5）。
            let cookie = b.session.get().cookie;
            let generation = b
                .session_generation
                .load(std::sync::atomic::Ordering::SeqCst);
            // 用 **捕获的旧 cookie** 注销（审查 E0-6）：用可变 client 会在
            // 等待期间切到新登录时把 **新会话** 在服务端注销掉。
            let _ = NeteaseClient::logout_with(&cookie).await;
            let _g = b.identity.lock();
            if b.session_generation
                .load(std::sync::atomic::Ordering::SeqCst)
                != generation
                || b.session.get().cookie != cookie
            {
                // stale：期间身份已变化 → 静默保留新登录
                return Ok(Value::Bool(false));
            }
            // 先落盘清除，成功后才清内存客户端（失败时用户仍保持登录态，
            // 界面显示具体原因而不是假退出）
            b.session
                .clear_login()
                .map_err(|e| BridgeError::new("IO", e))?;
            b.client.clear_cookie();
            b.session_generation
                .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(Value::Bool(true))
        }
        "session.updateSettings" => {
            // R1：读改写整体走事务（串行锁 + 先落盘后提交），不用旧快照
            b.session
                .update(|data| {
                    if let Some(q) = p.get("quality").and_then(|q| q.as_str()) {
                        if !q.trim().is_empty() {
                            data.quality = q.trim().to_string();
                        }
                    }
                    if let Some(s) = p.get("sources").and_then(|s| s.as_array()) {
                        let filtered: Vec<String> = s
                            .iter()
                            .filter_map(|x| x.as_str())
                            .filter(|x| SourceKind::parse(x).is_some())
                            .map(|x| x.trim().to_lowercase())
                            .collect();
                        if !filtered.is_empty() {
                            data.sources = filtered;
                        }
                    }
                    if let Some(d) = p.get("downloadDir").and_then(|d| d.as_str()) {
                        if !d.trim().is_empty() {
                            data.download_dir = d.trim().to_string();
                        }
                    }
                })
                .map_err(|e| BridgeError::new("IO", e))?;
            Ok(Value::Bool(true))
        }

        // ---------- 网易云只读接口 ----------
        "net.account" => {
            let account = b.client.account().await.map_err(BridgeError::from)?;
            Ok(serde_json::to_value(account).unwrap_or(Value::Null))
        }
        "net.userPlaylists" => {
            let uid = match p.get("uid").and_then(|u| u.as_i64()) {
                Some(u) => u,
                None => b.client.account().await.map_err(BridgeError::from)?.user_id,
            };
            let mut out = Vec::new();
            let mut offset = 0u32;
            loop {
                let page = b
                    .client
                    .user_playlists(uid, 50, offset)
                    .await
                    .map_err(BridgeError::from)?;
                let count = page.len();
                for pl in page {
                    out.push(serde_json::to_value(pl).unwrap_or(Value::Null));
                }
                if count == 0 {
                    break;
                }
                offset += count as u32;
                if count < 50 || offset > 1000 {
                    break;
                }
            }
            Ok(json!({ "playlists": out }))
        }
        "net.playlistDetail" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let playlist = b
                .client
                .playlist_detail(id)
                .await
                .map_err(BridgeError::from)?;
            let ids = playlist.track_ids.clone();
            let mut songs: Vec<Song> = Vec::with_capacity(ids.len());
            for chunk in ids.chunks(500) {
                let batch = b
                    .client
                    .song_details(chunk)
                    .await
                    .map_err(BridgeError::from)?;
                songs.extend(batch);
            }
            let missing = ids.len().saturating_sub(songs.len());
            let mut map = HashMap::new();
            for s in songs {
                map.insert(s.id, s);
            }
            let mut ordered: Vec<Value> = Vec::with_capacity(map.len());
            for id in &ids {
                if let Some(song) = map.remove(id) {
                    ordered.push(serde_json::to_value(song).unwrap_or(Value::Null));
                }
            }
            Ok(json!({
                "playlist": serde_json::to_value(playlist).unwrap_or(Value::Null),
                "songs": ordered,
                "missing": missing,
            }))
        }
        "net.songDetails" => {
            let ids: Vec<i64> = p
                .get("ids")
                .and_then(|i| i.as_array())
                .map(|a| a.iter().filter_map(|x| x.as_i64()).collect())
                .unwrap_or_default();
            let songs = b
                .client
                .song_details(&ids)
                .await
                .map_err(BridgeError::from)?;
            Ok(
                json!({ "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>() }),
            )
        }
        "net.search" => {
            let keywords = p
                .get("keywords")
                .and_then(|k| k.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if keywords.is_empty() {
                return Err(BridgeError::new("Business", "请输入搜索关键词"));
            }
            let limit = p.get("limit").and_then(|l| l.as_u64()).unwrap_or(50) as u32;
            let offset = p.get("offset").and_then(|l| l.as_u64()).unwrap_or(0) as u32;
            let (songs, total) = b
                .client
                .search_songs(&keywords, limit, offset)
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({
                "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>(),
                "total": total,
            }))
        }
        "net.songUrl" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let level = p.get("level").and_then(|l| l.as_str()).unwrap_or("higher");
            let url = b
                .client
                .song_url(id, level)
                .await
                .map_err(BridgeError::from)?;
            Ok(serde_json::to_value(url).unwrap_or(Value::Null))
        }
        "net.lyric" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let lyric = b.client.lyric(id).await.map_err(BridgeError::from)?;
            Ok(serde_json::to_value(lyric).unwrap_or(Value::Null))
        }
        "net.personalFm" => {
            let songs = b.client.personal_fm().await.map_err(BridgeError::from)?;
            Ok(
                json!({ "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>() }),
            )
        }
        "net.intelligenceList" => {
            let pid = p
                .get("playlistId")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 playlistId"))?;
            let sid = p.get("songId").and_then(|i| i.as_i64()).unwrap_or(0);
            let start = p
                .get("startMusicId")
                .and_then(|i| i.as_i64())
                .unwrap_or(sid);
            let songs = b
                .client
                .playmode_intelligence(pid, sid, start)
                .await
                .map_err(BridgeError::from)?;
            Ok(
                json!({ "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>() }),
            )
        }
        "net.similarSongs" => {
            // 相似歌曲（`/api/v1/discovery/simiSong`）：只读、可匿名。
            // **结构错误 ≠ 空结果**：上游缺 `songs` / 类型不对时明确报错
            // （`Decode`），合法空数组才返回空列表。
            let song_id = p
                .get("songId")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 songId"))?;
            let limit = p.get("limit").and_then(|l| l.as_u64()).unwrap_or(20).min(100) as u32;
            let offset = p.get("offset").and_then(|l| l.as_u64()).unwrap_or(0) as u32;
            let songs = b
                .client
                .similar_songs(song_id, limit, offset)
                .await
                .map_err(BridgeError::from)?;
            Ok(
                json!({ "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>() }),
            )
        }
        "net.topPlaylists" => {
            // 公开热门歌单（`/api/playlist/list`）：**只读、匿名可用**。
            // 上游参数：`{cat, order, limit, offset, total}`。
            let limit = p
                .get("limit")
                .and_then(|l| l.as_u64())
                .unwrap_or(12)
                .min(50) as u32;
            let offset = p.get("offset").and_then(|l| l.as_u64()).unwrap_or(0) as u32;
            let category = p.get("cat").and_then(|c| c.as_str()).unwrap_or("全部");
            let order = p.get("order").and_then(|o| o.as_str()).unwrap_or("hot");
            let playlists = b
                .client
                .top_playlists(category, order, limit, offset)
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({
                "playlists": playlists.iter().map(|pl| serde_json::to_value(pl).unwrap_or(Value::Null)).collect::<Vec<_>>(),
            }))
        }
        "net.artistSublist" => {
            // 分页取全（去重 / 终止保护 / 错误上抛），不再固定 100,0 一页
            let list = b
                .client
                .artist_sublist_all()
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({ "artists": list }))
        }
        "net.artistNewWorks" => {
            // 上游 `artist_new_song.js` 用的是 `{limit, startTimestamp}`
            // （`before` 缺省即当前时间），旧参数（offset / total）取不到数据。
            let limit = p
                .get("limit")
                .and_then(|v| v.as_u64())
                .unwrap_or(20)
                .min(100) as u32;
            let before = p.get("before").and_then(|v| v.as_i64());
            let list = b
                .client
                .artist_new_works(limit, before)
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({ "works": list }))
        }
        "net.artistTopSongs" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let songs = b
                .client
                .artist_top_songs(id, 50)
                .await
                .map_err(BridgeError::from)?;
            Ok(
                json!({ "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>() }),
            )
        }
        "net.artistAlbums" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let albums = b
                .client
                .artist_albums(id, 100, 0)
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({ "albums": albums }))
        }
        "net.artistDetail" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let detail = b
                .client
                .artist_detail(id)
                .await
                .map_err(BridgeError::from)?;
            Ok(serde_json::to_value(detail).unwrap_or(Value::Null))
        }

        // ---------- 歌单只读 ----------
        // 网络歌单为 **完全只读**：创建 / 改名 / 描述 / 增删曲 / 删除 / 重排
        // 等写 handler 已彻底移除（连同底层 API），任何写方法都会落到
        // 「未知方法」错误（回归见 tests/readonly.rs）。
        "net.albumDetail" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let detail = b.client.album_detail(id).await.map_err(BridgeError::from)?;
            Ok(json!({
                "album": serde_json::to_value(detail.album).unwrap_or(Value::Null),
                "songs": detail.songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>(),
            }))
        }

        // ---------- 在线目录（每日推荐 / 收藏专辑 / 目录搜索） ----------
        "net.dailySongs" => {
            // 每日推荐（`/api/v3/discovery/recommend/songs`，需登录）。
            let songs = b.client.daily_songs().await.map_err(BridgeError::from)?;
            Ok(
                json!({ "songs": songs.iter().map(|s| serde_json::to_value(s).unwrap_or(Value::Null)).collect::<Vec<_>>() }),
            )
        }
        "net.albumSublist" => {
            // 收藏专辑（`/api/album/sublist`）：分页取全（去重 / 终止保护 /
            // 错误上抛），条目为标准 {id,name,picUrl}。
            let albums = b
                .client
                .album_sublist_all()
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({ "albums": albums }))
        }
        "net.searchCatalog" => {
            // 目录搜索（`/api/cloudsearch/pc` type 10/100/1000）：匿名可用，
            // 与 `net.search`（单曲）同一 eapi 通道，响应 items + total。
            let keywords = p
                .get("keywords")
                .and_then(|k| k.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if keywords.is_empty() {
                return Err(BridgeError::new("Business", "请输入搜索关键词"));
            }
            let kind = match p.get("kind").and_then(|k| k.as_str()) {
                Some("playlist") => CatalogKind::Playlist,
                Some("artist") => CatalogKind::Artist,
                Some("album") => CatalogKind::Album,
                _ => {
                    return Err(BridgeError::new(
                        "Decode",
                        "kind 必须是 playlist / artist / album",
                    ))
                }
            };
            let limit = p.get("limit").and_then(|l| l.as_u64()).unwrap_or(30).min(100) as u32;
            let offset = p.get("offset").and_then(|l| l.as_u64()).unwrap_or(0) as u32;
            let (items, total) = b
                .client
                .search_catalog(kind, &keywords, limit, offset)
                .await
                .map_err(BridgeError::from)?;
            Ok(json!({
                "items": items.iter().map(|i| serde_json::to_value(i).unwrap_or(Value::Null)).collect::<Vec<_>>(),
                "total": total,
            }))
        }

        // ---------- 音源与播放地址 ----------
        "src.resolve" => {
            let song = parse_song(p.get("song").unwrap_or(p))?;
            // `bestAvailable: true`（iOS 默认最佳）：有限延时内并行候选、
            // 按可核验质量择优；缺省保持旧行为（官方 → 第三方顺序回退）。
            resolve_dispatch(b, &song, p, ResolvePurpose::Playback).await
        }
        "src.probeSource" => {
            let kind = p.get("kind").and_then(|k| k.as_str()).unwrap_or("");
            let source =
                SourceKind::parse(kind).ok_or_else(|| BridgeError::new("Decode", "未知音源"))?;
            let song = parse_song(p.get("song").unwrap_or(p))?;
            let ctx = parse_ctx(&song);
            let audio = b
                .resolver
                .resolve_one(source, &ctx)
                .await
                .map_err(|e| BridgeError::new("Business", e.to_string()))?;
            Ok(serde_json::to_value(audio).unwrap_or(Value::Null))
        }

        // ---------- 动态音源（数据式 manifest：添加 / 刷新 / 启停 / 验证 / 回退） ----------
        "src.customSources.list" => {
            let store = &b.custom_sources;
            let config = store.get();
            Ok(json!({
                "version": config.version,
                "updatedAt": config.updated_at,
                "sources": config.sources.iter().map(|s| s.sanitized()).collect::<Vec<_>>(),
                "loadIssue": store.load_issue(),
                "rollbackAvailable": store.rollback_available(),
            }))
        }
        "src.customSources.add" => {
            let entry = parse_custom_source(p)?;
            let store = &b.custom_sources;
            let mut config = store.get();
            if config.sources.iter().any(|s| s.id == entry.id) {
                return Err(BridgeError::new("Business", format!("音源 `{}` 已存在", entry.id)));
            }
            config.sources.push(entry.clone());
            store
                .set(config)
                .map_err(|e| BridgeError::new("Business", e))?;
            Ok(json!({ "added": true, "source": entry.sanitized() }))
        }
        "src.customSources.update" => {
            // 整条目替换（按 id）；请求头值如需保留须原样回传（UI 用
            // `setEnabled` 做启停，避免回传敏感头）。
            let entry = parse_custom_source(p)?;
            let store = &b.custom_sources;
            let mut config = store.get();
            let Some(slot) = config.sources.iter_mut().find(|s| s.id == entry.id) else {
                return Err(BridgeError::new("NotFound", format!("音源 `{}` 不存在", entry.id)));
            };
            *slot = entry.clone();
            store
                .set(config)
                .map_err(|e| BridgeError::new("Business", e))?;
            Ok(json!({ "updated": true, "source": entry.sanitized() }))
        }
        "src.customSources.setEnabled" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let enabled = p.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
            let store = &b.custom_sources;
            let mut config = store.get();
            let Some(slot) = config.sources.iter_mut().find(|s| s.id == id) else {
                return Err(BridgeError::new("NotFound", format!("音源 `{}` 不存在", id)));
            };
            slot.enabled = enabled;
            store
                .set(config)
                .map_err(|e| BridgeError::new("Business", e))?;
            Ok(json!({ "id": id, "enabled": enabled }))
        }
        "src.customSources.remove" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let store = &b.custom_sources;
            let mut config = store.get();
            if !config.sources.iter().any(|s| s.id == id) {
                return Err(BridgeError::new("NotFound", format!("音源 `{}` 不存在", id)));
            }
            config.sources.retain(|s| s.id != id);
            store
                .set(config)
                .map_err(|e| BridgeError::new("Business", e))?;
            Ok(json!({ "removed": true, "id": id }))
        }
        "src.customSources.refresh" => {
            // 从 HTTPS JSON manifest 拉取并原子替换；失败保留现配置。
            let url = p
                .get("url")
                .and_then(|u| u.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if url.is_empty() {
                return Err(BridgeError::new("Decode", "缺少 manifest url"));
            }
            let config = custom_source::fetch_manifest(b.resolver.http(), &url)
                .await
                .map_err(|e| BridgeError::new("Business", e))?;
            let count = config.sources.len();
            b.custom_sources
                .set(config)
                .map_err(|e| BridgeError::new("IO", e))?;
            Ok(json!({ "refreshed": true, "count": count }))
        }
        "src.customSources.rollback" => {
            let config = b
                .custom_sources
                .rollback()
                .map_err(|e| BridgeError::new("Business", e))?;
            Ok(json!({
                "rolledBack": true,
                "version": config.version,
                "sources": config.sources.iter().map(|s| s.sanitized()).collect::<Vec<_>>(),
            }))
        }
        "src.customSources.verify" => {
            // 用指定曲目（默认赵雷《彩虹下面》样本）实测解析 + 探测一条链路。
            let id = p
                .get("id")
                .and_then(|i| i.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let entry = b
                .custom_sources
                .get()
                .sources
                .into_iter()
                .find(|s| s.id == id)
                .ok_or_else(|| BridgeError::new("NotFound", format!("音源 `{}` 不存在", id)))?;
            let song = match p.get("song") {
                Some(v) => parse_song(v)?,
                None => sample_verify_song(),
            };
            let ctx = parse_ctx(&song);
            let quality = b.session.get().quality;
            let audio = custom_source::resolve_with_source(
                b.resolver.http(),
                &entry,
                &ctx,
                &quality,
            )
            .await
            .map_err(|e| BridgeError::new("Business", e.to_string()))?;
            let probed = tokio::time::timeout(
                std::time::Duration::from_secs(8),
                b.resolver.probe_best(&audio.url),
            )
            .await;
            let (ok, br, size, format, detail) = match probed {
                Ok(Ok((url, br, size, ext))) => (true, br, size, ext, format!("地址可用：{}", url)),
                Ok(Err(e)) => (false, 0, 0, String::new(), format!("地址不可用：{}", e)),
                Err(_) => (false, 0, 0, String::new(), "地址探测超时".to_string()),
            };
            Ok(json!({
                "id": entry.id,
                "ok": ok,
                "br": br,
                "size": size,
                "format": format,
                "detail": detail,
            }))
        }
        "src.customSources.search" => {
            let id = p
                .get("id")
                .and_then(|i| i.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let keywords = p
                .get("keywords")
                .and_then(|k| k.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            let limit = p.get("limit").and_then(|l| l.as_u64()).unwrap_or(20).min(50) as usize;
            let entry = b
                .custom_sources
                .get()
                .sources
                .into_iter()
                .find(|s| s.id == id)
                .ok_or_else(|| BridgeError::new("NotFound", format!("音源 `{}` 不存在", id)))?;
            let hits = custom_source::search_with_source(
                b.resolver.http(),
                &entry,
                &keywords,
                limit,
            )
            .await
            .map_err(|e| BridgeError::new("Business", e))?;
            Ok(json!({ "hits": hits }))
        }

        // ---------- 下载 ----------
        "dl.enqueue" => {
            let dlq = b
                .dlq
                .as_ref()
                .ok_or_else(|| BridgeError::new("IO", "下载队列不可用"))?;
            let song = parse_song(p.get("song").unwrap_or(p))?;
            let dir = p
                .get("dir")
                .and_then(|d| d.as_str())
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from(b.session.download_dir()))
                .to_string_lossy()
                .to_string();
            let resolved = resolve_dispatch(b, &song, p, ResolvePurpose::Download).await?;
            let url = resolved
                .get("url")
                .and_then(|u| u.as_str())
                .ok_or_else(|| BridgeError::new("Business", "未能解析到可下载地址"))?
                .to_string();
            let source = resolved
                .get("source")
                .and_then(|s| s.as_str())
                .map(|s| s.to_string());
            let note = resolved
                .get("note")
                .and_then(|n| n.as_str())
                .unwrap_or("")
                .to_string();
            let dir_override = p.get("dir").and_then(|d| d.as_str()).map(|s| s.to_string());
            // 目标歌单（Swift 侧稳定 ID 列表），随任务持久化
            let targets: Vec<String> = p
                .get("targets")
                .and_then(|t| t.as_array())
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str())
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();
            // 封面嵌入：**显式 opt-in**（`embedArtwork: true`）。
            // 不带该参数 → `None` → 行为与旧版完全一致（macOS / Tauri
            // 的下载链路不受影响）。
            let options = DlEnqueueOptions {
                artwork: parse_artwork_request(p, &song),
            };
            dlq.enqueue_with_options(
                song.id,
                &song.name,
                &song.artist_text(),
                &song.album.name,
                song.duration_ms,
                &url,
                Path::new(dir_override.as_deref().unwrap_or(&dir)),
                source,
                targets,
                options,
            )
            .map_err(|e| BridgeError::new("IO", e))?;
            Ok(json!({ "queued": true, "note": note }))
        }
        "dl.list" => {
            let dlq = b
                .dlq
                .as_ref()
                .ok_or_else(|| BridgeError::new("IO", "下载队列不可用"))?;
            let mut out = Vec::new();
            for t in dlq.list() {
                out.push(task_value(&t));
            }
            Ok(json!({ "tasks": out }))
        }
        "dl.retry" => {
            let dlq = b
                .dlq
                .as_ref()
                .ok_or_else(|| BridgeError::new("IO", "下载队列不可用"))?;
            let id = p
                .get("id")
                .and_then(|i| i.as_i64())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 id"))?;
            let task = dlq
                .task(id)
                .ok_or_else(|| BridgeError::new("NotFound", "任务不存在"))?;
            // 用 **在途集合** 判断「真的在下载」，而不是持久状态（审查 E0-8）：
            // 完成后的落盘失败会让持久状态停在 running，但下载其实已结束
            // —— 这种情况必须允许重试走 intent 恢复（不重下、不产生副本）。
            if dlq.is_active(id) {
                return Err(BridgeError::new("Business", "任务正在下载中"));
            }
            // **先本地恢复**：文件已落位且内容摘要一致 → 直接完成，
            // 不解析新地址（离线 / 音源解析服务失败时也能恢复，审查 E0-8）。
            if dlq.try_complete_from_intent(id).unwrap_or(false) {
                return Ok(json!({ "queued": false, "recovered": true }));
            }
            // 本地无法确认 → 才解析新地址并重新下载
            // 重建 Song 以重新解析地址
            let song = Song {
                id: task.id,
                name: task.name.clone(),
                artists: task
                    .artist
                    .split(" / ")
                    .map(|s| alger_core::netease::models::Artist {
                        id: 0,
                        name: s.to_string(),
                    })
                    .collect(),
                album: alger_core::netease::models::Album {
                    id: 0,
                    name: task.album.clone(),
                    pic_url: String::new(),
                },
                duration_ms: task.duration_ms,
                fee: 0,
                copyright: 0,
            };
            let resolved = resolve_dispatch(b, &song, p, ResolvePurpose::Download).await?;
            let url = resolved
                .get("url")
                .and_then(|u| u.as_str())
                .ok_or_else(|| BridgeError::new("Business", "未能解析到可下载地址"))?
                .to_string();
            let source = resolved
                .get("source")
                .and_then(|s| s.as_str())
                .map(|s| s.to_string());
            // 重试必须带上原任务的目标歌单（审查 P0-4）
            // 以及 **封面请求**（首次入队时选定的封面在重试时不得丢）。
            // 没有封面记录的旧任务 → `None`（行为与旧版一致）。
            let artwork = if task.artwork_url.is_some() || task.artwork_album_id.is_some() {
                Some(CoverRequest {
                    url: task.artwork_url.clone(),
                    album_id: task.artwork_album_id,
                })
            } else {
                None
            };
            dlq.enqueue_with_options(
                song.id,
                &song.name,
                &song.artist_text(),
                &song.album.name,
                song.duration_ms,
                &url,
                Path::new(&b.session.download_dir()),
                source,
                task.targets.clone(),
                DlEnqueueOptions { artwork },
            )
            .map_err(|e| BridgeError::new("IO", e))?;
            Ok(json!({ "queued": true, "recovered": false }))
        }
        "dl.clear" => {
            let dlq = b
                .dlq
                .as_ref()
                .ok_or_else(|| BridgeError::new("IO", "下载队列不可用"))?;
            let only_done = p.get("onlyDone").and_then(|v| v.as_bool()).unwrap_or(true);
            dlq.clear(only_done)
                .map_err(|e| BridgeError::new("IO", e))?;
            Ok(Value::Bool(true))
        }
        "dl.status" => {
            // 队列健康状态：载入问题与最近落盘错误必须对界面可见（审查 P0-3）
            match b.dlq.as_ref() {
                Some(dlq) => Ok(json!({
                    "available": true,
                    "loadIssue": dlq.load_issue(),
                    "lastError": dlq.last_error(),
                })),
                None => Ok(json!({
                    "available": false,
                    "loadIssue": Some("下载队列不可用".to_string()),
                    "lastError": Value::Null,
                })),
            }
        }

        // ---------- 标签 ----------
        "tags.read" => {
            let path = p
                .get("path")
                .and_then(|x| x.as_str())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 path"))?;
            let meta = tags::read_meta(Path::new(path)).map_err(tag_err)?;
            Ok(serde_json::to_value(meta).unwrap_or(Value::Null))
        }
        "tags.artwork" => {
            let path = p
                .get("path")
                .and_then(|x| x.as_str())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 path"))?;
            let b64 = tags::artwork_base64(Path::new(path)).map_err(tag_err)?;
            Ok(json!({ "base64": b64 }))
        }
        "tags.write" => {
            let path = p
                .get("path")
                .and_then(|x| x.as_str())
                .ok_or_else(|| BridgeError::new("Decode", "缺少 path"))?;
            let patch: TagPatch =
                serde_json::from_value(p.get("patch").cloned().unwrap_or(Value::Null))
                    .map_err(|e| BridgeError::new("Decode", format!("patch 无效：{}", e)))?;
            let meta = tags::write_tags(Path::new(path), &patch).map_err(tag_err)?;
            Ok(serde_json::to_value(meta).unwrap_or(Value::Null))
        }

        // ---------- 曲库扫描 ----------
        "lib.scan" => {
            let options: ScanOptions = serde_json::from_value(p.clone())
                .map_err(|e| BridgeError::new("Decode", format!("扫描参数无效：{}", e)))?;
            b.cancel.store(false, std::sync::atomic::Ordering::Relaxed);
            let cancel = Arc::clone(&b.cancel);
            let outbound = b.outbound.clone();
            // 阻塞扫描放独立线程，避免占住 tokio worker
            let summary = tokio::task::spawn_blocking(move || {
                core_scan(&options, &cancel, |meta| {
                    let _ = outbound.send(json!({
                        "ev": "scan",
                        "p": serde_json::to_value(meta).unwrap_or(Value::Null),
                    }));
                })
            })
            .await
            .map_err(|e| BridgeError::new("IO", format!("扫描任务失败：{}", e)))?;
            Ok(serde_json::to_value(summary).unwrap_or(Value::Null))
        }
        "lib.cancel" => {
            b.cancel.store(true, std::sync::atomic::Ordering::Relaxed);
            Ok(Value::Bool(true))
        }

        // ---------- 在线匹配元信息（MusicBrainz / CAA / AcoustID） ----------
        "meta.search" => {
            let req = SearchRequest {
                title: meta_str(p, "title").unwrap_or_default(),
                artist: meta_str(p, "artist").unwrap_or_default(),
                duration_ms: meta_u64(p, "durationMs"),
                limit: meta_u64(p, "limit").map(|v| v.min(100) as u32),
                token: meta_str(p, "token"),
            };
            if req.title.trim().is_empty() {
                return Err(BridgeError::new("Business", "搜索标题不能为空"));
            }
            let candidates = b.meta.search(&req).await.map_err(meta_err)?;
            Ok(json!({ "candidates": candidates }))
        }
        "meta.lookup" => {
            let req = LookupRequest {
                recording_id: meta_str(p, "recordingId").unwrap_or_default(),
                token: meta_str(p, "token"),
            };
            if req.recording_id.trim().is_empty() {
                return Err(BridgeError::new("Business", "缺少 recordingId"));
            }
            let candidate = b.meta.lookup(&req).await.map_err(meta_err)?;
            Ok(json!({ "candidate": candidate }))
        }
        "meta.release" => {
            let req = ReleaseRequest {
                release_id: meta_str(p, "releaseId").unwrap_or_default(),
                recording_id: meta_str(p, "recordingId"),
                token: meta_str(p, "token"),
            };
            if req.release_id.trim().is_empty() {
                return Err(BridgeError::new("Business", "缺少 releaseId"));
            }
            let detail = b.meta.release(&req).await.map_err(meta_err)?;
            Ok(json!({
                "release": detail.release,
                "tracks": detail.tracks,
            }))
        }
        "meta.artwork" => {
            let req = ArtworkRequest {
                release_id: meta_str(p, "releaseId").unwrap_or_default(),
                token: meta_str(p, "token"),
            };
            if req.release_id.trim().is_empty() {
                return Err(BridgeError::new("Business", "缺少 releaseId"));
            }
            let artwork = b.meta.artwork(&req).await.map_err(meta_err)?;
            Ok(json!({
                "artworkBase64": artwork.artwork_base64,
                "mimeType": artwork.mime_type,
                "releaseId": artwork.release_id,
            }))
        }
        "meta.fingerprint" => {
            let req = FingerprintRequest {
                path: meta_str(p, "path").unwrap_or_default(),
                api_key: meta_str(p, "apiKey").unwrap_or_default(),
                fpcalc_path: meta_str(p, "fpcalcPath"),
                token: meta_str(p, "token"),
            };
            if req.path.trim().is_empty() {
                return Err(BridgeError::new("Business", "缺少 path"));
            }
            let candidates = b.meta.fingerprint(&req).await.map_err(meta_err)?;
            Ok(json!({ "candidates": candidates }))
        }
        "meta.cancel" => {
            // 取消立即返回（不等待被取消的请求结束）：被取消的请求会自己回
            // 一条 `Cancelled` 错误响应。
            let token = meta_str(p, "token").unwrap_or_default();
            let _ = b.meta.cancel(&token);
            Ok(json!({ "cancelled": true }))
        }

        other => Err(BridgeError::new(
            "Unsupported",
            format!("未知方法：{}", other),
        )),
    }
}

/// 元信息参数读取（宽松：数字接受字符串 / 浮点）。
fn meta_str(p: &Value, key: &str) -> Option<String> {
    p.get(key)
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn meta_u64(p: &Value, key: &str) -> Option<u64> {
    p.get(key)
        .and_then(|v| v.as_u64())
        .or_else(|| {
            p.get(key)
                .and_then(|v| v.as_f64())
                .map(|f| f.max(0.0) as u64)
        })
        .or_else(|| {
            p.get(key)
                .and_then(|v| v.as_str())
                .and_then(|s| s.trim().parse::<u64>().ok())
        })
}

/// 元信息错误 → 桥接错误码。
fn meta_err(e: MetadataError) -> BridgeError {
    let code = match e {
        MetadataError::Cancelled => "Cancelled",
        MetadataError::MissingApiKey => "MissingApiKey",
        MetadataError::FpcalcMissing(_) => "FpcalcMissing",
        MetadataError::FileMissing(_) => "NotFound",
        MetadataError::Network(_) => "Network",
        MetadataError::Timeout => "Timeout",
        MetadataError::Http { .. } => "Http",
        MetadataError::Decode(_) => "Decode",
        MetadataError::NoArtwork => "NoArtwork",
        MetadataError::TooLarge { .. } => "TooLarge",
        MetadataError::Invalid(_) => "Business",
    };
    BridgeError::new(code, e.to_string())
}

fn tag_err(e: alger_core::tags::TagError) -> BridgeError {
    match e {
        alger_core::tags::TagError::Open { .. } => BridgeError::new("NotFound", e.to_string()),
        alger_core::tags::TagError::Write { .. } | alger_core::tags::TagError::Verify { .. } => {
            BridgeError::new("IO", e.to_string())
        }
        _ => BridgeError::new("Business", e.to_string()),
    }
}

fn task_value(t: &DlTask) -> Value {
    let percent = if t.total == 0 {
        0u32
    } else {
        ((t.downloaded as f64 / t.total as f64) * 100.0).clamp(0.0, 100.0) as u32
    };
    json!({
        "id": t.id,
        "name": t.name,
        "artist": t.artist,
        "album": t.album,
        "durationMs": t.duration_ms,
        "path": t.path,
        "downloaded": t.downloaded,
        "total": t.total,
        "percent": percent,
        "status": t.status,
        "error": t.error,
        "source": t.source,
        "createdAt": t.created_at,
        "updatedAt": t.updated_at,
        "targets": t.targets,
        "artworkUrl": t.artwork_url,
        "artworkAlbumId": t.artwork_album_id,
        "artworkError": t.artwork_error,
    })
}

/// 解析播放地址：优先官方，失败回退第三方（与 Tauri 命令层一致）。
async fn resolve_for(b: &Bridge, song: &Song) -> Res {    let quality = b.session.get().quality;
    let mut note: Option<String> = None;

    match b.client.song_url(song.id, &quality).await {
        Ok(official) => {
            if let Some(url) = official.url.clone() {
                if !official.free_trial {
                    match b.resolver.probe_best(&url).await {
                        Ok((url, br, size, _ext)) => {
                            return Ok(json!({
                                "url": url,
                                "br": if br > 0 { br } else { official.br },
                                "size": if size > 0 { size } else { official.size },
                                "source": "netease",
                                "sourceLabel": "网易云官方",
                                "thirdParty": false,
                                "note": note,
                            }));
                        }
                        Err(e) => {
                            note = Some(format!("官方链接不可用（{}），已尝试第三方音源", e));
                        }
                    }
                } else {
                    note = Some("官方链接为试听片段，已尝试第三方音源".into());
                }
            } else {
                note = Some("官方未返回可播放地址（可能为 VIP 或无版权），已尝试第三方音源".into());
            }
        }
        Err(e) => {
            note = Some(format!("官方接口请求失败（{}），已尝试第三方音源", e));
        }
    }

    let kinds: Vec<SourceKind> = b
        .session
        .get()
        .sources
        .iter()
        .filter_map(|s| SourceKind::parse(s))
        .collect();
    if kinds.is_empty() {
        return Err(BridgeError::new(
            "Business",
            format!(
                "{}；请在设置中至少启用一个第三方音源",
                note.unwrap_or_else(|| "未配置可用的第三方音源".into())
            ),
        ));
    }
    let ctx = parse_ctx(song);
    match b.resolver.resolve(&ctx, &kinds).await {
        Ok(audio) => Ok(json!({
            "url": audio.url,
            "br": audio.br,
            "size": audio.size,
            "source": audio.source,
            "sourceLabel": audio.source_label,
            "thirdParty": true,
            "note": note,
        })),
        Err(failures) => {
            let detail = failures
                .iter()
                .map(|(k, e)| format!("{}：{}", k.label(), e))
                .collect::<Vec<_>>()
                .join("；");
            Err(BridgeError::new(
                "Business",
                format!(
                    "{}{}",
                    note.unwrap_or_else(|| "所有音源解析失败".into()),
                    if detail.is_empty() {
                        String::new()
                    } else {
                        format!("。{}", detail)
                    }
                ),
            ))
        }
    }
}

/// 从协议参数解析动态音源条目（camelCase 或 snake_case 均可）。
fn parse_custom_source(p: &Value) -> Result<CustomSourceEntry, BridgeError> {
    let entry: CustomSourceEntry = serde_json::from_value(p.clone())
        .map_err(|e| BridgeError::new("Decode", format!("音源配置无效：{}", e)))?;
    let v = serde_json::to_value(&entry).unwrap_or(Value::Null);
    custom_source::validate_config(&json!({
        "version": custom_source::MANIFEST_VERSION,
        "sources": [v],
    }))
    .map_err(|e| BridgeError::new("Business", e))?;
    Ok(entry)
}

/// `src.customSources.verify` 的默认实测曲目：赵雷《彩虹下面》
/// （样本 id 1295824647 / 3329707791，282.88s 单曲版）。
fn sample_verify_song() -> Song {
    Song {
        id: 1295824647,
        name: "彩虹下面".to_string(),
        artists: vec![alger_core::netease::models::Artist {
            id: 0,
            name: "赵雷".to_string(),
        }],
        album: alger_core::netease::models::Album {
            id: 0,
            name: "无法长大".to_string(),
            pic_url: String::new(),
        },
        duration_ms: 282_880,
        fee: 0,
        copyright: 0,
    }
}

/// 按参数选择解析路径：`bestAvailable: true` → 最佳候选（并行择优）；
/// 缺省 → 旧行为（`resolve_for`）。`dl.*` 传 `ResolvePurpose::Download`。
async fn resolve_dispatch(b: &Bridge, song: &Song, p: &Value, purpose: ResolvePurpose) -> Res {
    let best = p
        .get("bestAvailable")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    if !best {
        return resolve_for(b, song).await;
    }
    let exclude: Vec<String> = p
        .get("excludeSources")
        .and_then(|a| a.as_array())
        .map(|a| {
            a.iter()
                .filter_map(|x| x.as_str())
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty())
                .collect()
        })
        .unwrap_or_default();
    resolve_best(b, song, &exclude, purpose).await
}

/// 单个候选源的超时（解析 / 探测分列，均为有限延时）。
const BEST_SOURCE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(8);
const BEST_PROBE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(6);
/// 官方阶梯整体超时（多档回退仍在有限延时内）。
const BEST_OFFICIAL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(12);

/// 最佳候选解析（`bestAvailable: true`）：
///
/// - **官方**：会话档位优先的 bounded 阶梯（`best::official_ladder`，必含
///   lossless / hires 与低档；`free_trial` 试听与坏链降级继续）；
/// - **内置第三方**（会话启用的音源，可被 `excludeSources` 排除）与
///   **动态音源**（启用且声明 resolve 能力）**并行**解析；
/// - 每个候选都经 `probe_best` **实测**（码率 / 大小 / 封装魔数）：
///   坏链、超时只记录原因，绝不阻断其它候选；试听片段（估算时长明显
///   短于曲目）丢弃；质量分级只看实测（声称 bitrate 不作数，第三方大
///   数字声称不得冒充无损）；
/// - 择优按用途分流：播放候选限 iPhone 官方规格格式（含 FLAC），下载
///   候选可保存即可；
/// - `excludeSources` 的稳定 id：`netease` / 内置音源名（`pyncmd`…）/
///   动态音源 id——播放失败后由上层原样回传以排除坏源重试。
async fn resolve_best(b: &Bridge, song: &Song, exclude: &[String], purpose: ResolvePurpose) -> Res {
    let ctx = parse_ctx(song);
    let session = b.session.get();
    let quality = session.quality.clone();
    let kinds: Vec<SourceKind> = session
        .sources
        .iter()
        .filter_map(|s| SourceKind::parse(s))
        .collect();
    let customs: Vec<CustomSourceEntry> = b
        .custom_sources
        .get()
        .sources
        .into_iter()
        .filter(|s| s.allows_playback())
        .filter(|s| purpose != ResolvePurpose::Download || s.allows_download())
        .collect();

    let mut reasons: Vec<String> = Vec::new();
    let mut set: tokio::task::JoinSet<Result<Option<Candidate>, String>> =
        tokio::task::JoinSet::new();

    // 1) 官方 bounded 阶梯（`excludeSources` 含 `netease` 时整体跳过）。
    if !exclude.iter().any(|e| e == "netease") {
        let client = Arc::clone(&b.client);
        let resolver = Arc::clone(&b.resolver);
        let levels = best::official_ladder(&quality);
        let id = song.id;
        set.spawn(async move {
            let out = tokio::time::timeout(BEST_OFFICIAL_TIMEOUT, async {
                for level in &levels {
                    match client.song_url(id, level).await {
                        Ok(official) => {
                            if official.free_trial {
                                continue; // 试听片段：降级下一档
                            }
                            let Some(url) = official.url.clone() else { continue };
                            match tokio::time::timeout(
                                BEST_PROBE_TIMEOUT,
                                resolver.probe_best(&url),
                            )
                            .await
                            {
                                Ok(Ok((url, br, size, ext))) => {
                                    return Some(Candidate {
                                        url,
                                        br: if br > 0 { br } else { official.br },
                                        size: if size > 0 { size } else { official.size },
                                        format: ext,
                                        source: "netease".to_string(),
                                        source_label: "网易云官方".to_string(),
                                        third_party: false,
                                    });
                                }
                                Ok(Err(_)) => continue,     // 坏链：降级下一档
                                Err(_) => continue,          // 探测超时：降级
                            }
                        }
                        Err(_) => continue, // 该档请求失败：继续回退
                    }
                }
                None
            })
            .await;
            match out {
                Ok(Some(c)) => Ok(Some(c)),
                Ok(None) => Err("网易云官方：各档位均未返回可用完整地址".to_string()),
                Err(_) => Err("网易云官方：阶梯请求超时".to_string()),
            }
        });
    }

    // 2) 内置第三方（会话启用 − exclude），各自独立限时。
    for kind in kinds {
        if exclude.iter().any(|e| e == kind.as_str()) {
            continue;
        }
        let resolver = Arc::clone(&b.resolver);
        let ctx = ctx.clone();
        set.spawn(async move {
            let label = kind.label().to_string();
            let resolved =
                tokio::time::timeout(BEST_SOURCE_TIMEOUT, resolver.resolve_one(kind, &ctx)).await;
            let audio = match resolved {
                Ok(Ok(a)) => a,
                Ok(Err(e)) => return Err(format!("{}：{}", label, e)),
                Err(_) => return Err(format!("{}：解析超时", label)),
            };
            probe_candidate(&resolver, audio.url, audio.size, kind.as_str(), &label, true).await
        });
    }

    // 3) 动态音源（启用 − exclude），与内置源并行。
    for entry in customs {
        if exclude.iter().any(|e| e == &entry.id) {
            continue;
        }
        let resolver = Arc::clone(&b.resolver);
        let ctx = ctx.clone();
        let quality = quality.clone();
        set.spawn(async move {
            let label = if entry.name.trim().is_empty() {
                entry.id.clone()
            } else {
                entry.name.clone()
            };
            let resolved = tokio::time::timeout(
                BEST_SOURCE_TIMEOUT,
                custom_source::resolve_with_source(resolver.http(), &entry, &ctx, &quality),
            )
            .await;
            let audio = match resolved {
                Ok(Ok(a)) => a,
                Ok(Err(e)) => return Err(format!("{}：{}", label, e)),
                Err(_) => return Err(format!("{}：解析超时", label)),
            };
            // 第三方声称码率一律不采信；实测 br=0 就按未知分级。
            probe_candidate(&resolver, audio.url, 0, &entry.id, &label, true).await
        });
    }

    // 收集：全部候选源都有限时，汇合即有限延时窗口。
    let mut candidates: Vec<Candidate> = Vec::new();
    while let Some(joined) = set.join_next().await {
        match joined {
            Ok(Ok(Some(c))) => candidates.push(c),
            Ok(Ok(None)) => {}
            Ok(Err(reason)) => reasons.push(reason),
            Err(_) => reasons.push("音源任务异常".to_string()),
        }
    }

    // 4) 择优（用途过滤 + 完整录音过滤 + 实测分级）。
    let mut ranked = candidates.clone();
    let picked = best::pick_best(std::mem::take(&mut candidates), &ctx, purpose);
    let Some(picked) = picked else {
        let detail = if reasons.is_empty() {
            String::new()
        } else {
            format!("。{}", reasons.join("；"))
        };
        return Err(BridgeError::new(
            "Business",
            format!("所有候选均不可用（无通过验证的完整录音）{}", detail),
        ));
    };
    ranked.retain(|c| best::purpose_accepted(c, purpose));
    ranked.sort_by(|a, c| {
        best::quality_tier(c)
            .cmp(&best::quality_tier(a))
            .then(c.br.cmp(&a.br))
            .then(a.third_party.cmp(&c.third_party))
            .then(c.size.cmp(&a.size))
    });
    let note = format!(
        "最佳可用：{} 个通过验证的候选，已选 {}（{}）",
        ranked.len().max(1),
        picked.source_label,
        if picked.format.is_empty() {
            "格式未知".to_string()
        } else {
            format!("{} / {}kbps", picked.format, picked.br / 1000)
        }
    );
    Ok(json!({
        "url": picked.url,
        "br": picked.br,
        "size": picked.size,
        "format": picked.format,
        "source": picked.source,
        "sourceLabel": picked.source_label,
        "thirdParty": picked.third_party,
        "note": note,
        "candidates": ranked,
    }))
}

/// 探测候选地址并组装 Candidate（坏链 / 超时返回 Err，不抛出）。
async fn probe_candidate(
    resolver: &Resolver,
    url: String,
    fallback_size: i64,
    source: &str,
    label: &str,
    third_party: bool,
) -> Result<Option<Candidate>, String> {
    match tokio::time::timeout(BEST_PROBE_TIMEOUT, resolver.probe_best(&url)).await {
        Ok(Ok((url, br, size, ext))) => Ok(Some(Candidate {
            url,
            br,
            size: if size > 0 { size } else { fallback_size },
            format: ext,
            source: source.to_string(),
            source_label: label.to_string(),
            third_party,
        })),
        Ok(Err(e)) => Err(format!("{} 地址不可用：{}", label, e)),
        Err(_) => Err(format!("{} 地址探测超时", label)),
    }
}

#[cfg(test)]
mod artwork_optin_tests {
    use super::*;
    use serde_json::json;

    fn song() -> Song {
        Song {
            id: 1,
            name: "晴天".into(),
            artists: vec![alger_core::netease::models::Artist {
                id: 2,
                name: "周杰伦".into(),
            }],
            album: alger_core::netease::models::Album {
                id: 3,
                name: "叶惠美".into(),
                pic_url: "https://example.invalid/cover.jpg".into(),
            },
            duration_ms: 1000,
            fee: 0,
            copyright: 0,
        }
    }

    /// **默认（不带 embedArtwork）→ 不请求封面**：macOS / Tauri 的
    /// 既有下载行为必须完全不变。
    #[test]
    fn no_opt_in_means_no_artwork() {
        let params = json!({ "song": { "id": 1, "name": "晴天" } });
        assert!(parse_artwork_request(&params, &song()).is_none());
    }

    /// 显式 opt-in → 取显式地址 + 显式专辑 id。
    #[test]
    fn explicit_opt_in_uses_given_fields() {
        let params = json!({
            "embedArtwork": true,
            "artworkUrl": "https://example.invalid/explicit.png",
            "albumId": 99,
        });
        let request = parse_artwork_request(&params, &song()).expect("必须得到封面请求");
        assert_eq!(
            request.url.as_deref(),
            Some("https://example.invalid/explicit.png")
        );
        assert_eq!(request.album_id, Some(99));
    }

    /// opt-in 但没给地址 → 退回曲目自带的 `album.picUrl` / `album.id`。
    #[test]
    fn opt_in_falls_back_to_song_album() {
        let params = json!({ "embedArtwork": true });
        let request = parse_artwork_request(&params, &song()).expect("必须得到封面请求");
        assert_eq!(
            request.url.as_deref(),
            Some("https://example.invalid/cover.jpg")
        );
        assert_eq!(request.album_id, Some(3));
    }

    /// opt-in 但既没有地址也没有专辑 id → 不发封面请求。
    #[test]
    fn opt_in_without_any_cover_info_is_dropped() {
        let mut bare = song();
        bare.album.pic_url = String::new();
        bare.album.id = 0;
        let params = json!({ "embedArtwork": true });
        assert!(parse_artwork_request(&params, &bare).is_none());
    }

    /// `embedArtwork: false` → 显式关闭。
    #[test]
    fn explicit_false_means_no_artwork() {
        let params = json!({ "embedArtwork": false, "artworkUrl": "https://example.invalid/x.png" });
        assert!(parse_artwork_request(&params, &song()).is_none());
    }
}

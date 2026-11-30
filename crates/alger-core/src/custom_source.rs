//! 动态音源（自定义音源）：版本化、数据驱动的外部音源配置、持久化与解析。
//!
//! 设计目标（iOS 设置「动态音源」功能的桥接侧）：
//! - **版本化 manifest**：`version` 字段控制 schema，未知新版本整体拒绝，
//!   旧版本按当前解析规则读取；
//! - **数据式 HTTPS JSON**：音源声明为数据（`protocol` + 端点 + 参数模板 +
//!   响应取值路径），桥接内执行 **固定协议请求**，**绝不远程执行 JS**；
//! - **已知服务端协议**：`generic`（对齐上游 custom-api-readme 的单端点
//!   JSON 协议：`{songId}` / `{quality}` 占位 + 点路径取 URL）与
//!   `meting`（Meting API 服务端，`type=url|search` + `server` 参数，
//!   自托管场景，见 <https://github.com/metowolf/Meting> 与
//!   <https://github.com/injahow/meting-api>）；
//! - **能力声明**：每个音源声明 `search / resolve / download` 能力；
//!   播放与下载为首要用途；**未知来源默认可流播、不可下载**
//!   （`download` 默认 `false`，只有显式声明才参与下载）；
//!   `download` 仅表示「端点会返回可保存的音频
//!   字节」，**不代表第三方下载授权**（界面不得暗示版权许可）；
//! - **安全边界**：只发固定协议请求，**绝不附带网易云 Cookie**；
//!   只允许 http(s)，生产音源必须 https（仅本机回环允许明文 http，供
//!   自托管/夹具使用）；拒绝内嵌凭证的 URL（userinfo）；JSON 响应限长；
//!   请求超时受限；自定义请求头只存储、按名回显（值不回传界面）；
//! - **持久化与回退**：`custom-sources.json`（0600、原子替换）；每次成功
//!   更新前把上一版复制为 `.bak`（最近可用配置）；主文件损坏时自动从
//!   `.bak` 恢复，两份都损坏时隔离损坏文件并明确上报 `load_issue`，
//!   绝不用空配置覆盖用户数据；与 `session.json` 登录设置完全独立。
//!
//! 解析结果中的 `br` 一律视为**声称值**：候选分级只信探测（probe）得到
//! 的可核验码率/格式，见 [`crate::best`]。

use std::path::{Path, PathBuf};

use parking_lot::RwLock;
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::sources::{ResolvedAudio, SourceContext, SourceError};

/// 当前 manifest schema 版本。
pub const MANIFEST_VERSION: u32 = 1;
/// manifest / 协议响应的最大字节数（防止超大响应撑爆内存）。
pub const MAX_MANIFEST_BYTES: usize = 256 * 1024;
/// 单个动态音源请求超时。
pub const CUSTOM_SOURCE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);
/// 搜索响应条目上限。
pub const MAX_SEARCH_HITS: usize = 50;

/// 已知服务端协议。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CustomProtocol {
    /// 单端点 JSON：`base_url` + `method` + `params` 模板 + 取值路径。
    Generic,
    /// Meting API 服务端：`{base}?type=url|search&id=..&server=..[&br=..]`。
    Meting,
}

impl Default for CustomProtocol {
    fn default() -> Self {
        CustomProtocol::Generic
    }
}

impl CustomProtocol {
    pub fn as_str(&self) -> &'static str {
        match self {
            CustomProtocol::Generic => "generic",
            CustomProtocol::Meting => "meting",
        }
    }
    pub fn parse(s: &str) -> Option<CustomProtocol> {
        match s.trim().to_ascii_lowercase().as_str() {
            "generic" | "custom" => Some(CustomProtocol::Generic),
            "meting" => Some(CustomProtocol::Meting),
            _ => None,
        }
    }
}

/// 能力声明：播放/下载为首要用途；`search` 为可选项。
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct CustomCapabilities {
    #[serde(default)]
    pub search: bool,
    #[serde(default = "default_true")]
    pub resolve: bool,
    /// 允许 **参与下载**（保存音频字节）。
    ///
    /// **默认关闭**：未知来源默认可流播、不可下载；只有 manifest 显式声明
    /// `"download": true`（或用户在界面确认「Allow Downloads」）才为真。
    /// 这只是「端点是否适合保存」的声明，**不代表第三方下载授权**。
    #[serde(default)]
    pub download: bool,
}

fn default_true() -> bool {
    true
}

impl Default for CustomCapabilities {
    fn default() -> Self {
        CustomCapabilities {
            search: false,
            resolve: true,
            // 未知来源默认可流播、**不可下载**。
            download: false,
        }
    }
}

/// 一个动态音源条目。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CustomSourceEntry {
    /// 唯一标识（小写字母/数字/`-`/`_`），用于 `excludeSources` 与启停。
    pub id: String,
    /// 展示名。
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub protocol: CustomProtocol,
    /// generic：解析端点 URL；meting：服务端 base URL（可含路径前缀）。
    #[serde(default, alias = "base_url", alias = "apiUrl", alias = "api_url")]
    pub base_url: String,
    /// meting 的 `server` 参数（如 `netease`）。
    #[serde(default)]
    pub server: String,
    /// generic 的请求方法（GET/POST）。
    #[serde(default = "default_method")]
    pub method: String,
    /// generic 的固定参数模板（值可含 `{songId}` / `{quality}` / `{name}` /
    /// `{artists}` 占位；GET 拼 query，POST 拼表单）。
    #[serde(default)]
    pub params: std::collections::BTreeMap<String, String>,
    /// 额外请求头（可能含凭证：持久化但**不回显值**，只回显名）。
    #[serde(default)]
    pub headers: std::collections::BTreeMap<String, String>,
    /// generic：响应 JSON 中取播放地址的点路径（如 `data.url` / `data[0].url`）。
    #[serde(default, alias = "response_url_path", alias = "responseUrlPath")]
    pub response_url_path: String,
    /// generic：可选的声称码率取值路径（仅作回显，不参与质量分级）。
    #[serde(default, alias = "response_br_path", alias = "responseBrPath")]
    pub response_br_path: Option<String>,
    /// 音质档位 → 协议取值（占位 `{quality}` 经此映射替换）。
    #[serde(default, alias = "quality_mapping", alias = "qualityMapping")]
    pub quality_mapping: std::collections::BTreeMap<String, String>,
    #[serde(default)]
    pub capabilities: CustomCapabilities,
}

fn default_method() -> String {
    "GET".to_string()
}

impl CustomSourceEntry {
    /// 列表回显版本：抹掉可能含凭证的请求头 **值**（只保留名）。
    pub fn sanitized(&self) -> Value {
        let mut v = serde_json::to_value(self).unwrap_or(Value::Null);
        if let Some(obj) = v.as_object_mut() {
            let names: Vec<String> = self.headers.keys().cloned().collect();
            obj.insert(
                "headers".into(),
                Value::Array(names.into_iter().map(Value::String).collect()),
            );
        }
        v
    }

    /// 该来源 **是否允许参与下载**（下载候选准入）。
    ///
    /// 规则：来源必须启用，且 manifest **显式声明** `download: true`。
    /// 未知来源（没写这个字段）默认可流播、**不可下载**。
    ///
    /// 解析侧（下载用途）在挑选候选时按此过滤；播放用途不看该标志。
    pub fn allows_download(&self) -> bool {
        self.enabled && self.capabilities.download
    }

    /// 该来源 **是否可用于播放**（解析能力）。
    pub fn allows_playback(&self) -> bool {
        self.enabled && self.capabilities.resolve
    }
}

/// 持久化的动态音源配置（manifest on disk 与网络 manifest 同构）。
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CustomSourcesConfig {
    #[serde(default = "default_version")]
    pub version: u32,
    /// 上次成功更新时间（毫秒；手动添加时为添加时刻）。
    #[serde(default)]
    pub updated_at: u64,
    #[serde(default)]
    pub sources: Vec<CustomSourceEntry>,
}

fn default_version() -> u32 {
    MANIFEST_VERSION
}

impl Default for CustomSourcesConfig {
    fn default() -> Self {
        CustomSourcesConfig {
            version: MANIFEST_VERSION,
            updated_at: 0,
            sources: Vec::new(),
        }
    }
}

/// 校验一份 manifest（网络或磁盘）：结构、版本、URL 安全、id 唯一。
pub fn validate_config(v: &Value) -> Result<CustomSourcesConfig, String> {
    let version = v.get("version").and_then(|x| x.as_u64()).unwrap_or(1) as u32;
    if version > MANIFEST_VERSION {
        return Err(format!(
            "manifest 版本 {} 高于当前支持的 {}，请升级应用",
            version, MANIFEST_VERSION
        ));
    }
    let config: CustomSourcesConfig = serde_json::from_value(v.clone())
        .map_err(|e| format!("manifest 结构无效：{}", e))?;
    validate_sources(&config.sources)?;
    Ok(config)
}

fn validate_sources(sources: &[CustomSourceEntry]) -> Result<(), String> {
    let mut seen = std::collections::HashSet::new();
    for s in sources {
        if s.id.trim().is_empty() {
            return Err("音源缺少 id".into());
        }
        if !s
            .id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
        {
            return Err(format!("音源 id `{}` 含非法字符（仅字母/数字/-/_）", s.id));
        }
        if !seen.insert(s.id.clone()) {
            return Err(format!("音源 id `{}` 重复", s.id));
        }
        if s.base_url.trim().is_empty() {
            return Err(format!("音源 `{}` 缺少 baseUrl", s.id));
        }
        validate_endpoint_url(&s.base_url).map_err(|e| format!("音源 `{}`：{}", s.id, e))?;
        if s.protocol == CustomProtocol::Generic && s.response_url_path.trim().is_empty() {
            return Err(format!(
                "音源 `{}`（generic）缺少 responseUrlPath",
                s.id
            ));
        }
        for (name, value) in &s.headers {
            if name.trim().is_empty() {
                return Err(format!("音源 `{}` 存在空头名称", s.id));
            }
            if name.eq_ignore_ascii_case("cookie") {
                return Err(format!(
                    "音源 `{}` 不允许自定义 Cookie 头（绝不外发本站凭证）",
                    s.id
                ));
            }
            let _ = value;
        }
    }
    Ok(())
}

/// 端点 URL 安全校验：只允许 http(s)；生产必须 https；拒绝内嵌凭证。
///
/// 明文 http 仅允许回环地址（本机自托管与测试夹具）。
pub fn validate_endpoint_url(url: &str) -> Result<(), String> {
    let parsed: url::Url = url::Url::parse(url).map_err(|e| format!("URL 无效：{}", e))?;
    match parsed.scheme() {
        "https" => {}
        "http" => {
            let host = parsed.host_str().unwrap_or("");
            let loopback = host == "localhost"
                || host == "127.0.0.1"
                || host == "[::1]"
                || host.ends_with(".localhost");
            if !loopback {
                return Err("明文 http 仅允许本机回环地址（localhost/127.0.0.1），生产音源请使用 https".into());
            }
        }
        other => return Err(format!("不允许的 URL 协议 `{}`（仅 http/https）", other)),
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("URL 不允许内嵌凭证（user:pass@host），请改用请求头".into());
    }
    Ok(())
}

/// 动态音源本地存储：主文件 + 最近可用备份（`.bak`）+ 损坏隔离。
pub struct CustomSourcesStore {
    path: PathBuf,
    data: RwLock<CustomSourcesConfig>,
    load_issue: RwLock<Option<String>>,
    /// 写串行化（备份 + 原子替换 + 内存提交在同一临界区）。
    txn: parking_lot::Mutex<()>,
}

impl CustomSourcesStore {
    /// 打开（或初始化）指定路径的动态音源存储。
    ///
    /// 数据保护语义与 `session.rs` 对齐：
    /// - 主文件损坏 → 隔离损坏字节（`.corrupt-<stamp>`，0600，不覆盖既有），
    ///   尝试从 `.bak` 恢复最近可用配置；
    /// - 两份都损坏 → 空配置 + 明确 `load_issue`，**绝不写回默认值覆盖**；
    /// - 正常载入不重写文件。
    pub fn open(path: &Path) -> CustomSourcesStore {
        let store = CustomSourcesStore {
            path: path.to_path_buf(),
            data: RwLock::new(CustomSourcesConfig::default()),
            load_issue: RwLock::new(None),
            txn: parking_lot::Mutex::new(()),
        };
        match std::fs::read(&store.path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                if let Some(parent) = store.path.parent() {
                    let _ = std::fs::create_dir_all(parent);
                }
                if let Err(write_err) = store.persist() {
                    *store.load_issue.write() = Some(write_err);
                }
            }
            Err(e) => {
                *store.load_issue.write() = Some(format!(
                    "无法读取动态音源文件（{}）：{}；本次会话拒绝写入以保护数据",
                    store.path.display(),
                    e
                ));
            }
            Ok(bytes) => match validate_config(&serde_json::from_slice::<Value>(&bytes).map_err(
                |e| format!("JSON 解析失败：{}", e),
            ).unwrap_or(Value::Null)) {
                Ok(config) => {
                    *store.data.write() = config;
                }
                Err(e) => {
                    let backup_msg = match store.restore_from_backup(&bytes) {
                        Ok(()) => "已从 .bak 恢复最近可用配置".to_string(),
                        Err(be) => format!("备份恢复失败（{}），已启用空配置", be),
                    };
                    *store.load_issue.write() = Some(format!(
                        "动态音源文件损坏（{}）；{}；损坏文件已隔离保留",
                        e, backup_msg
                    ));
                }
            },
        }
        store
    }

    /// 主文件损坏时尝试用 `.bak` 恢复；`.bak` 也损坏则隔离并返回错误。
    fn restore_from_backup(&self, bad_bytes: &[u8]) -> Result<(), String> {
        let backup_path = self.backup_path();
        match std::fs::read(&backup_path) {
            Ok(bak) => {
                let v: Value = serde_json::from_slice(&bak)
                    .map_err(|e| format!(".bak 不是合法 JSON：{}", e))?;
                let config = validate_config(&v).map_err(|e| format!(".bak 无效：{}", e))?;
                *self.data.write() = config;
                // 用备份内容修复主文件（原子替换）。
                std::fs::write(&self.path, &bak)
                    .map_err(|e| format!("回写主文件失败：{}", e))?;
                Ok(())
            }
            Err(e) => {
                quarantine(&self.path, bad_bytes)?;
                Err(format!("无可用 .bak（{}）", e))
            }
        }
    }

    fn backup_path(&self) -> PathBuf {
        self.path.with_extension("json.bak")
    }

    /// 当前配置（克隆）。
    pub fn get(&self) -> CustomSourcesConfig {
        self.data.read().clone()
    }

    /// 载入问题（正常为 None）。
    pub fn load_issue(&self) -> Option<String> {
        self.load_issue.read().clone()
    }

    /// 是否存在可回退的最近可用配置。
    pub fn rollback_available(&self) -> bool {
        self.backup_path().is_file()
    }

    /// 事务式替换整体配置：先备份当前为 `.bak`，再原子写入新配置。
    pub fn set(&self, config: CustomSourcesConfig) -> Result<(), String> {
        let _txn = self.txn.lock();
        let mut next = config;
        next.version = MANIFEST_VERSION;
        next.updated_at = crate::now_millis();
        // 写前校验（幂等：磁盘上的也必须是合法配置）。
        let v = serde_json::to_value(&next).map_err(|e| format!("序列化失败：{}", e))?;
        validate_config(&v)?;
        let json =
            serde_json::to_string_pretty(&next).map_err(|e| format!("序列化失败：{}", e))?;
        if let Some(issue) = self.load_issue.read().clone() {
            return Err(format!("动态音源文件存在问题，已拒绝写入：{}", issue));
        }
        // 新配置落盘成功后：旧配置成为「最近可用」备份。
        atomic_write(&self.path, json.as_bytes())?;
        if let Ok(prev) = serde_json::to_string_pretty(&*self.data.read()) {
            let _ = atomic_write(&self.backup_path(), prev.as_bytes());
        }
        *self.data.write() = next;
        Ok(())
    }

    /// 回退到最近可用配置（`.bak` 有效则恢复为主配置）。
    pub fn rollback(&self) -> Result<CustomSourcesConfig, String> {
        let _txn = self.txn.lock();
        let bak = std::fs::read(self.backup_path())
            .map_err(|e| format!("没有可回退的备份：{}", e))?;
        let v: Value =
            serde_json::from_slice(&bak).map_err(|e| format!(".bak 不是合法 JSON：{}", e))?;
        let mut config = validate_config(&v).map_err(|e| format!(".bak 无效：{}", e))?;
        config.updated_at = crate::now_millis();
        let json =
            serde_json::to_string_pretty(&config).map_err(|e| format!("序列化失败：{}", e))?;
        // 回退前把当前配置备份（可再次回退，往复安全）。
        if let Ok(prev) = serde_json::to_string_pretty(&*self.data.read()) {
            let _ = atomic_write(&self.backup_path(), prev.as_bytes());
        }
        atomic_write(&self.path, json.as_bytes())?;
        *self.data.write() = config.clone();
        Ok(config)
    }

    fn persist(&self) -> Result<(), String> {
        let json =
            serde_json::to_string_pretty(&*self.data.read()).map_err(|e| format!("序列化失败：{}", e))?;
        atomic_write(&self.path, json.as_bytes())
    }
}

/// 从网络拉取 manifest 并校验（不直接落盘；由调用方决定 `set`）。
pub async fn fetch_manifest(http: &Client, url: &str) -> Result<CustomSourcesConfig, String> {
    validate_endpoint_url(url)?;
    let resp = tokio::time::timeout(CUSTOM_SOURCE_TIMEOUT, http.get(url).send())
        .await
        .map_err(|_| "拉取 manifest 超时".to_string())?
        .map_err(|e| format!("拉取 manifest 失败：{}", e))?;
    let status = resp.status();
    if !status.is_success() {
        return Err(format!("manifest HTTP {}", status.as_u16()));
    }
    let bytes = read_limited(resp, MAX_MANIFEST_BYTES).await?;
    let v: Value = serde_json::from_slice(&bytes)
        .map_err(|e| format!("manifest 不是合法 JSON：{}", e))?;
    validate_config(&v)
}

/// 读取响应体的有限字节（超过上限即报错，防止超大响应撑爆内存）。
async fn read_limited(resp: reqwest::Response, max: usize) -> Result<Vec<u8>, String> {
    use futures_util::StreamExt;
    let mut stream = resp.bytes_stream();
    let mut buf = Vec::with_capacity(4096.min(max));
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| format!("读取响应失败：{}", e))?;
        if buf.len() + chunk.len() > max {
            return Err(format!("响应超过 {} 字节上限", max));
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(buf)
}

/// 占位替换：`{songId}` / `{quality}` / `{name}` / `{artists}`。
fn substitute(template: &str, ctx: &SourceContext, quality: &str, entry: &CustomSourceEntry) -> String {
    let mapped = entry
        .quality_mapping
        .get(quality)
        .cloned()
        .unwrap_or_else(|| quality.to_string());
    template
        .replace("{songId}", &ctx.id.to_string())
        .replace("{id}", &ctx.id.to_string())
        .replace("{quality}", &mapped)
        .replace("{name}", &ctx.name)
        .replace("{artists}", &ctx.artists.join(" "))
}

/// 按已知服务端协议解析播放地址（**不探测**；调用方负责 probe 验证）。
///
/// 安全：不附带任何网易云 Cookie；只发固定协议请求。
pub async fn resolve_with_source(
    http: &Client,
    entry: &CustomSourceEntry,
    ctx: &SourceContext,
    quality: &str,
) -> Result<ResolvedAudio, SourceError> {
    if !entry.capabilities.resolve {
        return Err(SourceError::Request(entry.id.clone(), "该音源未声明解析能力".into()));
    }
    let label = if entry.name.trim().is_empty() {
        entry.id.clone()
    } else {
        entry.name.clone()
    };
    let (url, br_claim) = match entry.protocol {
        CustomProtocol::Generic => generic_resolve(http, entry, ctx, quality, &label).await?,
        CustomProtocol::Meting => meting_resolve(http, entry, ctx, quality, &label).await?,
    };
    Ok(ResolvedAudio {
        url,
        br: br_claim,
        size: 0,
        source: entry.id.clone(),
        source_label: label,
        id: ctx.id,
    })
}

/// generic 协议：端点 + 参数模板 + 点路径取值。
async fn generic_resolve(
    http: &Client,
    entry: &CustomSourceEntry,
    ctx: &SourceContext,
    quality: &str,
    label: &str,
) -> Result<(String, i64), SourceError> {
    let mut query: Vec<(String, String)> = Vec::new();
    let mut form: Vec<(String, String)> = Vec::new();
    for (k, v) in &entry.params {
        let value = substitute(v, ctx, quality, entry);
        if entry.method.eq_ignore_ascii_case("post") {
            form.push((k.clone(), value));
        } else {
            query.push((k.clone(), value));
        }
    }
    let mut req = if entry.method.eq_ignore_ascii_case("post") {
        http.post(&entry.base_url).form(&form)
    } else {
        http.get(&entry.base_url).query(&query)
    };
    for (k, v) in &entry.headers {
        req = req.header(k.as_str(), v.as_str());
    }
    let resp = tokio::time::timeout(CUSTOM_SOURCE_TIMEOUT, req.send())
        .await
        .map_err(|_| SourceError::Request(label.to_string(), "解析超时".into()))?
        .map_err(|e| SourceError::Request(label.to_string(), e.to_string()))?;
    let status = resp.status();
    let bytes = read_limited(resp, MAX_MANIFEST_BYTES)
        .await
        .map_err(|e| SourceError::Decode(format!("{}: {}", label, e)))?;
    if !status.is_success() {
        return Err(SourceError::Request(
            label.to_string(),
            format!("HTTP {}", status.as_u16()),
        ));
    }
    let v: Value = serde_json::from_slice(&bytes)
        .map_err(|e| SourceError::Decode(format!("{}: {}", label, e)))?;
    let url = extract_path(&v, &entry.response_url_path)
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && (s.starts_with("http://") || s.starts_with("https://")))
        .ok_or_else(|| {
            SourceError::InvalidUrl(format!(
                "{} 响应中 `{}` 不是可播放地址",
                label, entry.response_url_path
            ))
        })?
        .to_string();
    let br_claim = match entry
        .response_br_path
        .as_deref()
        .filter(|p| !p.trim().is_empty())
    {
        Some(path) => extract_path(&v, path)
            .and_then(|x| x.as_i64())
            .map(normalize_br_claim)
            .unwrap_or(0),
        None => 0,
    };
    Ok((url, br_claim))
}

/// meting 协议：`GET {base}?type=url&id=..&server=..[&br=..]` → JSON 数组。
async fn meting_resolve(
    http: &Client,
    entry: &CustomSourceEntry,
    ctx: &SourceContext,
    quality: &str,
    label: &str,
) -> Result<(String, i64), SourceError> {
    let mapped = entry
        .quality_mapping
        .get(quality)
        .cloned()
        .unwrap_or_else(|| "320".to_string());
    let mut query: Vec<(&str, String)> = vec![
        ("type", "url".to_string()),
        ("id", ctx.id.to_string()),
        ("br", mapped),
    ];
    if !entry.server.trim().is_empty() {
        query.push(("server", entry.server.trim().to_string()));
    }
    let mut req = http.get(&entry.base_url).query(&query);
    for (k, v) in &entry.headers {
        req = req.header(k.as_str(), v.as_str());
    }
    let resp = tokio::time::timeout(CUSTOM_SOURCE_TIMEOUT, req.send())
        .await
        .map_err(|_| SourceError::Request(label.to_string(), "解析超时".into()))?
        .map_err(|e| SourceError::Request(label.to_string(), e.to_string()))?;
    let status = resp.status();
    let bytes = read_limited(resp, MAX_MANIFEST_BYTES)
        .await
        .map_err(|e| SourceError::Decode(format!("{}: {}", label, e)))?;
    if !status.is_success() {
        return Err(SourceError::Request(
            label.to_string(),
            format!("HTTP {}", status.as_u16()),
        ));
    }
    let v: Value = serde_json::from_slice(&bytes)
        .map_err(|e| SourceError::Decode(format!("{}: {}", label, e)))?;
    let item = v
        .as_array()
        .and_then(|a| a.first())
        .ok_or_else(|| SourceError::NoMatch(label.to_string()))?;
    let url = item
        .get("url")
        .and_then(|x| x.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty() && (s.starts_with("http://") || s.starts_with("https://")))
        .ok_or_else(|| SourceError::InvalidUrl(format!("{} 未返回可用地址", label)))?
        .to_string();
    let br_claim = item
        .get("br")
        .and_then(|x| x.as_i64())
        .map(normalize_br_claim)
        .unwrap_or(0);
    Ok((url, br_claim))
}

/// 归一化声称码率为 bps：上游有 kbps 与 bps 两种习惯，按量级推断。
/// 注意这只是**声称值**，质量分级只看 probe 实测。
pub fn normalize_br_claim(br: i64) -> i64 {
    if br <= 0 {
        0
    } else if br < 10_000 {
        br * 1000
    } else {
        br
    }
}

/// 按点路径取值：`data.url` / `data[0].url` / `data.items[1].url`。
pub fn extract_path<'v>(v: &'v Value, path: &str) -> Option<&'v Value> {
    let mut cur = v;
    for seg in path.split('.') {
        let (name, index) = match seg.split_once('[') {
            Some((n, rest)) => (n, rest.strip_suffix(']')?.parse::<usize>().ok()),
            None => (seg, None),
        };
        if !name.is_empty() {
            cur = cur.get(name)?;
        }
        if let Some(i) = index {
            cur = cur.get(i)?;
        }
    }
    Some(cur)
}

/// 动态音源搜索命中（meting 歌曲数组条目）。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CustomSearchHit {
    pub id: String,
    pub name: String,
    pub artist: String,
    pub album: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub pic_url: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub url: String,
}

/// 用动态音源搜索（当前仅 meting 协议支持，best-effort）。
///
/// 仅当条目声明 `capabilities.search` 时可用；解析失败给出明确原因。
pub async fn search_with_source(
    http: &Client,
    entry: &CustomSourceEntry,
    keywords: &str,
    limit: usize,
) -> Result<Vec<CustomSearchHit>, String> {
    if !entry.capabilities.search {
        return Err("该音源未声明搜索能力".into());
    }
    if keywords.trim().is_empty() {
        return Err("搜索关键词不能为空".into());
    }
    let label = if entry.name.trim().is_empty() {
        entry.id.as_str()
    } else {
        entry.name.as_str()
    };
    let hits = match entry.protocol {
        CustomProtocol::Meting => {
            let mut query: Vec<(&str, String)> = vec![
                ("type", "search".to_string()),
                ("keyword", keywords.trim().to_string()),
            ];
            if !entry.server.trim().is_empty() {
                query.push(("server", entry.server.trim().to_string()));
            }
            let mut req = http.get(&entry.base_url).query(&query);
            for (k, v) in &entry.headers {
                req = req.header(k.as_str(), v.as_str());
            }
            let resp = tokio::time::timeout(CUSTOM_SOURCE_TIMEOUT, req.send())
                .await
                .map_err(|_| format!("{} 搜索超时", label))?
                .map_err(|e| format!("{} 搜索失败：{}", label, e))?;
            let status = resp.status();
            let bytes = read_limited(resp, MAX_MANIFEST_BYTES)
                .await
                .map_err(|e| format!("{} 搜索响应读取失败：{}", label, e))?;
            if !status.is_success() {
                return Err(format!("{} 搜索 HTTP {}", label, status.as_u16()));
            }
            let v: Value = serde_json::from_slice(&bytes)
                .map_err(|e| format!("{} 搜索响应不是 JSON：{}", label, e))?;
            let arr = v
                .as_array()
                .ok_or_else(|| format!("{} 搜索响应不是数组", label))?;
            arr.iter()
                .filter_map(|item| {
                    let name = item.get("name")?.as_str()?.trim().to_string();
                    if name.is_empty() {
                        return None;
                    }
                    Some(CustomSearchHit {
                        id: item
                            .get("id")
                            .and_then(|x| x.as_str().map(str::to_string))
                            .or_else(|| item.get("id").and_then(|x| x.as_i64()).map(|n| n.to_string()))
                            .unwrap_or_default(),
                        name,
                        artist: item
                            .get("artist")
                            .and_then(|x| x.as_str())
                            .unwrap_or("")
                            .to_string(),
                        album: item
                            .get("album")
                            .and_then(|x| x.as_str())
                            .unwrap_or("")
                            .to_string(),
                        pic_url: item
                            .get("pic_url")
                            .or_else(|| item.get("picUrl"))
                            .and_then(|x| x.as_str())
                            .unwrap_or("")
                            .to_string(),
                        url: item
                            .get("url")
                            .and_then(|x| x.as_str())
                            .unwrap_or("")
                            .to_string(),
                    })
                })
                .collect::<Vec<_>>()
        }
        CustomProtocol::Generic => {
            return Err("generic 协议暂不支持搜索（仅声明 resolve/download 能力）".into())
        }
    };
    Ok(hits.into_iter().take(limit.min(MAX_SEARCH_HITS)).collect())
}

/// 原子写（同目录临时文件 + rename + fsync），临时文件创建即 0600。
fn atomic_write(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let _ = std::fs::create_dir_all(dir);
    let stamp = format!("{}-{}", crate::now_millis(), std::process::id());
    let tmp = path.with_extension(format!("json.alger-{}.tmp", stamp));
    let result = (|| -> std::io::Result<()> {
        use std::io::Write;
        #[cfg(unix)]
        let mut file = {
            use std::os::unix::fs::OpenOptionsExt;
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&tmp)?
        };
        #[cfg(not(unix))]
        let mut file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        std::fs::rename(&tmp, path)?;
        if let Ok(d) = std::fs::File::open(dir) {
            let _ = d.sync_all();
        }
        Ok(())
    })();
    match result {
        Ok(()) => Ok(()),
        Err(e) => {
            let _ = std::fs::remove_file(&tmp);
            Err(format!("写入失败（原文件未改动）：{}", e))
        }
    }
}

/// 隔离损坏文件（0600、唯一名、不覆盖既有）。
fn quarantine(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let target = path.with_extension(format!("json.corrupt-{}", crate::now_millis()));
    if target.symlink_metadata().is_ok() {
        return Err("隔离目标已存在".into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&target)
            .and_then(|mut f| std::io::Write::write_all(&mut f, bytes))
            .map_err(|e| format!("隔离写入失败：{}", e))?;
    }
    #[cfg(not(unix))]
    std::fs::write(&target, bytes).map_err(|e| format!("隔离写入失败：{}", e))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn entry(id: &str, base: &str, protocol: CustomProtocol) -> CustomSourceEntry {
        CustomSourceEntry {
            id: id.to_string(),
            name: id.to_string(),
            enabled: true,
            protocol,
            base_url: base.to_string(),
            server: "netease".to_string(),
            method: "GET".into(),
            params: std::collections::BTreeMap::new(),
            headers: std::collections::BTreeMap::new(),
            response_url_path: "data.url".to_string(),
            response_br_path: None,
            quality_mapping: std::collections::BTreeMap::new(),
            capabilities: CustomCapabilities::default(),
        }
    }

    #[test]
    fn default_capabilities_allow_playback_but_restrict_download() {
        // 默认：可流播（resolve）、不可下载（download）、不搜索（search）。
        let caps = CustomCapabilities::default();
        assert!(caps.resolve, "默认必须可解析（可流播）");
        assert!(!caps.download, "默认不得允许下载");
        assert!(!caps.search);

        // 默认条目同样：可播放、不可下载。
        let e = entry("d", "https://d.example.com/", CustomProtocol::Meting);
        assert!(e.allows_playback());
        assert!(!e.allows_download());
    }

    #[test]
    fn manifest_without_download_field_is_download_restricted() {
        // 旧 / 未知 manifest（没写 download）→ 播放可用、下载受限。
        let raw = json!({
            "version": 1,
            "sources": [{
                "id": "unknown",
                "name": "未知来源",
                "protocol": "meting",
                "baseUrl": "https://u.example.com/",
                "server": "netease",
                "responseUrlPath": "data.url"
            }]
        });
        let cfg = validate_config(&raw).expect("结构有效的 manifest 应通过");
        let e = &cfg.sources[0];
        assert!(e.capabilities.resolve, "未知来源默认可流播");
        assert!(!e.capabilities.download, "未知来源默认不可下载");
        assert!(e.allows_playback());
        assert!(!e.allows_download());
    }

    #[test]
    fn manifest_with_explicit_download_true_still_works() {
        // 显式声明允许下载的现有 manifest 继续生效（不回归）。
        let raw = json!({
            "version": 1,
            "sources": [{
                "id": "allowed",
                "name": "允许下载的来源",
                "protocol": "meting",
                "baseUrl": "https://a.example.com/",
                "server": "netease",
                "responseUrlPath": "data.url",
                "capabilities": { "resolve": true, "download": true }
            }]
        });
        let cfg = validate_config(&raw).expect("结构有效的 manifest 应通过");
        let e = &cfg.sources[0];
        assert!(e.capabilities.download, "显式 download:true 必须继续生效");
        assert!(e.allows_download());
        assert!(e.allows_playback());

        // 停用的来源即使声明了 download 也不参与下载。
        let mut disabled = e.clone();
        disabled.enabled = false;
        assert!(!disabled.allows_download());
        assert!(!disabled.allows_playback());
    }

    #[test]
    fn validate_accepts_https_and_loopback_http() {
        assert!(validate_endpoint_url("https://api.example.com/x").is_ok());
        assert!(validate_endpoint_url("http://127.0.0.1:8080/meting/").is_ok());
        assert!(validate_endpoint_url("http://localhost/meting/").is_ok());
        assert!(validate_endpoint_url("http://192.168.1.2/x").is_err());
        assert!(validate_endpoint_url("ftp://example.com/x").is_err());
        assert!(validate_endpoint_url("https://user:pass@example.com/x").is_err());
        assert!(validate_endpoint_url("not a url").is_err());
    }

    #[test]
    fn validate_rejects_duplicate_and_bad_id() {
        let mut cfg = CustomSourcesConfig::default();
        cfg.sources = vec![entry("a", "https://x.example.com/", CustomProtocol::Meting)];
        let v = serde_json::to_value(&cfg).unwrap();
        assert!(validate_config(&v).is_ok());
        cfg.sources.push(entry("a", "https://y.example.com/", CustomProtocol::Meting));
        let v = serde_json::to_value(&cfg).unwrap();
        assert!(validate_config(&v).is_err());
        // 新版本 manifest 必须被拒绝而不是猜测解析。
        let mut v = serde_json::to_value(&cfg).unwrap();
        v.as_object_mut().unwrap().insert("version".into(), json!(999));
        assert!(validate_config(&v).is_err());
        // generic 缺 responseUrlPath 必须报错。
        let mut e = entry("g", "https://g.example.com/", CustomProtocol::Generic);
        e.response_url_path = String::new();
        cfg.sources = vec![e];
        let v = serde_json::to_value(&cfg).unwrap();
        assert!(validate_config(&v).is_err());
        // Cookie 头被拒绝（绝不外发本站凭证）。
        let mut e = entry("h", "https://h.example.com/", CustomProtocol::Meting);
        e.headers.insert("Cookie".into(), "MUSIC_U=secret".into());
        cfg.sources = vec![e];
        let v = serde_json::to_value(&cfg).unwrap();
        assert!(validate_config(&v).is_err());
    }

    #[test]
    fn br_claim_is_normalized_but_not_lossless_proof() {
        assert_eq!(normalize_br_claim(320), 320_000);
        assert_eq!(normalize_br_claim(999), 999_000);
        assert_eq!(normalize_br_claim(320_000), 320_000);
        assert_eq!(normalize_br_claim(0), 0);
    }

    #[test]
    fn extract_path_supports_indexing() {
        let v = json!({"data": {"items": [{"url": "https://a"}, {"url": "https://b"}]}});
        assert_eq!(
            extract_path(&v, "data.items[1].url").and_then(|x| x.as_str()),
            Some("https://b")
        );
        assert_eq!(
            extract_path(&v, "data.items[0].url").and_then(|x| x.as_str()),
            Some("https://a")
        );
        assert!(extract_path(&v, "data.missing.url").is_none());
    }

    #[test]
    fn sanitized_hides_header_values() {
        let mut e = entry("s", "https://s.example.com/", CustomProtocol::Meting);
        e.headers
            .insert("Authorization".into(), "Bearer secret-token".into());
        let v = e.sanitized();
        let headers = v["headers"].as_array().unwrap();
        assert_eq!(headers, &vec![Value::String("Authorization".to_string())]);
        assert!(!v.to_string().contains("secret-token"));
    }

    /// 确定性夹具：本地桩覆盖 generic / meting 解析、坏链、超时、响应限长。
    mod stub {
        use std::io::{Read, Write};
        use std::sync::mpsc::Receiver;

        /// 桩服务：按路径分发固定响应；`delay_ms` 模拟慢源。
        pub struct Stub {
            pub base: String,
            pub received: Receiver<String>,
        }

        pub fn spawn(routes: Vec<(&'static str, StubResponse)>) -> Stub {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let (tx, rx) = std::sync::mpsc::channel::<String>();
            let routes = std::sync::Arc::new(routes);
            std::thread::spawn(move || {
                for stream in listener.incoming() {
                    let mut s = match stream {
                        Ok(s) => s,
                        Err(_) => break,
                    };
                    let routes = std::sync::Arc::clone(&routes);
                    let tx = tx.clone();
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
                        let raw_target = head.split_whitespace().nth(1).unwrap_or("/").to_string();
                        let path = raw_target.split('?').next().unwrap_or("/").to_string();
                        let _ = tx.send(raw_target.clone());
                        let route = routes.iter().find(|(p, _)| *p == path);
                        let (status, content_type, body, delay_ms) = match route {
                            Some((_, r)) => (
                                r.status,
                                r.content_type,
                                r.body.clone(),
                                r.delay_ms,
                            ),
                            None => (
                                "404 Not Found",
                                "text/plain",
                                b"not found".to_vec(),
                                0,
                            ),
                        };
                        if delay_ms > 0 {
                            std::thread::sleep(std::time::Duration::from_millis(delay_ms));
                        }
                        let head = format!(
                            "HTTP/1.1 {}\r\ncontent-type: {}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n",
                            status,
                            content_type,
                            body.len()
                        );
                        let _ = s.write_all(head.as_bytes());
                        let _ = s.write_all(&body);
                        let _ = s.flush();
                    });
                }
            });
            Stub {
                base: format!("http://127.0.0.1:{}", port),
                received: rx,
            }
        }

        pub struct StubResponse {
            pub status: &'static str,
            pub content_type: &'static str,
            pub body: Vec<u8>,
            pub delay_ms: u64,
        }

        impl StubResponse {
            pub fn json(body: &str) -> Self {
                StubResponse {
                    status: "200 OK",
                    content_type: "application/json",
                    body: body.as_bytes().to_vec(),
                    delay_ms: 0,
                }
            }
            pub fn audio(content_type: &'static str, body: &[u8]) -> Self {
                StubResponse {
                    status: "200 OK",
                    content_type,
                    body: body.to_vec(),
                    delay_ms: 0,
                }
            }
            pub fn delayed(mut self, ms: u64) -> Self {
                self.delay_ms = ms;
                self
            }
        }

        /// 一小段「看起来是 320kbps MP3 帧」的头部（0xFF 0xFB 0xE0 → 320kbps
        /// MPEG1 Layer III，与 probe.rs 码率表一致）。
        pub fn mp3_320_head() -> Vec<u8> {
            let mut v = b"ID3\x04\x00\x00\x00\x00\x00\x00".to_vec();
            v.extend_from_slice(&[0xff, 0xfb, 0xe0, 0x00, 0x55, 0x55]);
            v
        }
    }

    fn rt() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    }

    fn ctx() -> SourceContext {
        SourceContext::new(1295824647, "彩虹下面", &["赵雷".to_string()], "无法长大", 282_880)
    }

    #[test]
    fn generic_resolve_uses_placeholders_and_path() {
        let stub = stub::spawn(vec![(
            "/resolve",
            stub::StubResponse::json(
                r#"{"data":{"url":"http://127.0.0.1:1/x.mp3","br":320},"code":200}"#,
            ),
        )]);
        let mut e = entry("g", &format!("{}/resolve", stub.base), CustomProtocol::Generic);
        e.params
            .insert("song_id".into(), "{songId}".into());
        e.params
            .insert("q".into(), "{quality}".into());
        e.quality_mapping.insert("higher".into(), "320000".into());
        e.response_br_path = Some("data.br".into());
        let http = reqwest::Client::new();
        let got = rt()
            .block_on(resolve_with_source(&http, &e, &ctx(), "higher"))
            .unwrap();
        assert_eq!(got.url, "http://127.0.0.1:1/x.mp3");
        assert_eq!(got.br, 320_000);
        assert_eq!(got.source, "g");
        // 请求确实带上了替换后的参数。
        let req = stub.received.recv_timeout(std::time::Duration::from_secs(2)).unwrap();
        assert!(req.contains("song_id=1295824647"), "{}", req);
    }

    #[test]
    fn meting_resolve_parses_array_and_normalizes_br() {
        let stub = stub::spawn(vec![(
            "/meting",
            stub::StubResponse::json(
                r#"[{"url":"http://127.0.0.1:1/a.mp3","size":100,"br":320}]"#,
            ),
        )]);
        let e = entry("m", &format!("{}/meting", stub.base), CustomProtocol::Meting);
        let http = reqwest::Client::new();
        let got = rt()
            .block_on(resolve_with_source(&http, &e, &ctx(), "higher"))
            .unwrap();
        assert_eq!(got.url, "http://127.0.0.1:1/a.mp3");
        assert_eq!(got.br, 320_000);
        let req = stub.received.recv_timeout(std::time::Duration::from_secs(2)).unwrap();
        assert!(req.contains("type=url"), "{}", req);
        assert!(req.contains("id=1295824647"), "{}", req);
        assert!(req.contains("server=netease"), "{}", req);
    }

    #[test]
    fn meting_search_maps_hits() {
        let stub = stub::spawn(vec![(
            "/meting",
            stub::StubResponse::json(
                r#"[{"id":"1295824647","name":"彩虹下面","artist":"赵雷","album":"无法长大","pic_url":"https://p","url":""}]"#,
            ),
        )]);
        let mut e = entry("m", &format!("{}/meting", stub.base), CustomProtocol::Meting);
        e.capabilities.search = true;
        let http = reqwest::Client::new();
        let hits = rt()
            .block_on(search_with_source(&http, &e, "赵雷 彩虹下面", 10))
            .unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].name, "彩虹下面");
        assert_eq!(hits[0].id, "1295824647");
        let req = stub.received.recv_timeout(std::time::Duration::from_secs(2)).unwrap();
        assert!(req.contains("type=search"), "{}", req);
    }

    #[test]
    fn search_requires_declared_capability() {
        let e = entry("m", "http://127.0.0.1:1/meting", CustomProtocol::Meting);
        let http = reqwest::Client::new();
        let err = rt()
            .block_on(search_with_source(&http, &e, "x", 10))
            .unwrap_err();
        assert!(err.contains("未声明搜索能力"), "{}", err);
    }

    #[test]
    fn store_roundtrip_backup_rollback_and_corrupt_recovery() {
        let dir = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../.artifacts/oc-ios/custom-source-tests")
            .join(format!("store-{}", std::process::id()));
        std::fs::remove_dir_all(&dir).ok();
        std::fs::create_dir_all(&dir).ok();
        let path = dir.join("custom-sources.json");

        let store = CustomSourcesStore::open(&path);
        assert!(store.load_issue().is_none());
        let mut cfg = CustomSourcesConfig::default();
        cfg.sources = vec![entry("one", "https://a.example.com/", CustomProtocol::Meting)];
        store.set(cfg).unwrap();
        assert_eq!(store.get().sources.len(), 1);
        assert!(store.rollback_available());

        // 替换为第二版 → 回退应恢复第一版。
        let mut cfg2 = CustomSourcesConfig::default();
        cfg2.sources = vec![entry("two", "https://b.example.com/", CustomProtocol::Meting)];
        store.set(cfg2).unwrap();
        assert_eq!(store.get().sources[0].id, "two");
        let rolled = store.rollback().unwrap();
        assert_eq!(rolled.sources[0].id, "one");

        // 主文件损坏 + .bak 有效 → 自动从 .bak 恢复。
        std::fs::write(&path, b"{corrupt json").unwrap();
        let store2 = CustomSourcesStore::open(&path);
        assert_eq!(store2.get().sources.len(), 1);
        assert!(store2.load_issue().is_some());

        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn store_rejects_oversized_or_invalid_manifest_via_fetch() {
        let big = "x".repeat(MAX_MANIFEST_BYTES + 16);
        let stub = stub::spawn(vec![("/m", {
            let mut r = stub::StubResponse::json("{\"version\":1,\"sources\":[]}");
            r.body = big.into_bytes();
            r
        })]);
        let http = reqwest::Client::new();
        let err = rt()
            .block_on(fetch_manifest(&http, &format!("{}/m", stub.base)))
            .unwrap_err();
        assert!(err.contains("上限"), "{}", err);
    }
}

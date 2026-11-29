//! 封面（artwork）下载与嵌入：**iOS 下载链路的可选能力**。
//!
//! 设计约束（纵切要求，逐条对应实现）：
//! - **明确 opt-in**：只有调用方显式给出 [`CoverRequest`] 时才下载 /
//!   嵌入封面；macOS / Tauri 的既有下载行为 **完全不变**（默认 `None`）。
//! - **有界**：请求超时（[`ARTWORK_TIMEOUT`]）+ 字节上限
//!   （[`MAX_ARTWORK_BYTES`]，与标签内核的协议上限一致），
//!   并且按 **真实内容签名** 校验 JPEG / PNG（坏图不写进文件）。
//! - **不破坏音频**：嵌入走 **既有 Rust tags 内核**（只改标签区，不转码），
//!   **已有有效封面保留**（不覆盖），其他标签原样保留。
//! - **失败仍可交付**：封面拿不到 / 坏图 / 容器不支持 → 音频照常落位，
//!   用户仍能正常播放（封面是增强，不是前置条件）。

use std::path::Path;

use base64::Engine as _;
use serde::{Deserialize, Serialize};

use crate::tags::{self, TagError};

/// 封面体积上限（4 MiB；与标签内核 [`tags::MAX_ARTWORK_BYTES`] 一致）。
///
/// 标签内核通过单行 JSON 协议回读封面时也有同样的上限（base64 膨胀
/// 4/3 后仍在 8 MiB 行限内），两处保持一致，避免「能写进去、读不回来」。
pub const MAX_ARTWORK_BYTES: usize = 4 * 1024 * 1024;

/// 封面下载超时（整体预算；含连接）。
pub const ARTWORK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(20);

/// 图片类型（**只认 JPEG / PNG**；其余一律拒绝）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageKind {
    Jpeg,
    Png,
}

impl ImageKind {
    /// MIME 类型（写标签时用）。
    pub fn mime(&self) -> &'static str {
        match self {
            ImageKind::Jpeg => "image/jpeg",
            ImageKind::Png => "image/png",
        }
    }

    /// 按 **内容签名** 判定图片类型。
    ///
    /// 不信 `Content-Type`、不信扩展名：CDN 经常把图片标成
    /// `application/octet-stream`，也有把 HTML 错误页当成图片返回的。
    pub fn sniff(bytes: &[u8]) -> Option<Self> {
        if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return Some(ImageKind::Jpeg);
        }
        if bytes.len() >= 8
            && bytes[0] == 0x89
            && bytes[1] == b'P'
            && bytes[2] == b'N'
            && bytes[3] == b'G'
            && bytes[4] == 0x0D
            && bytes[5] == 0x0A
            && bytes[6] == 0x1A
            && bytes[7] == 0x0A
        {
            return Some(ImageKind::Png);
        }
        None
    }
}

/// 封面嵌入请求（**opt-in**）。
///
/// `None`（整个请求为 `None`）= 不做封面；这正是 macOS / Tauri 的既有行为。
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CoverRequest {
    /// 封面图片地址（http / https）。
    #[serde(default)]
    pub url: Option<String>,
    /// 专辑 id（同一录音发行的封面来源）。
    ///
    /// **仅作可追溯与后续解析用**：下载队列不持有网易云客户端，
    /// 拿不到 id → 图片地址的映射；实际取图一律走 [`Self::url`]。
    /// 队列层只拿到 id 时按「无封面」处理（音频照常交付）。
    #[serde(default)]
    pub album_id: Option<i64>,
}

impl CoverRequest {
    /// 请求是否带可用的图片地址。
    pub fn has_url(&self) -> bool {
        self.url
            .as_deref()
            .map(|u| !u.trim().is_empty())
            .unwrap_or(false)
    }
}

/// 封面嵌入结果。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EmbedOutcome {
    /// 已把封面写进文件。
    Embedded,
    /// 文件里 **已有有效封面** → 保留原有，未覆盖。
    KeptExisting,
}

/// 下载封面：**超时 + 字节上限 + 真实签名校验**。
///
/// 失败一律返回 `Err`（调用方按「封面失败不影响音频交付」处理）。
pub async fn fetch_artwork(
    client: &reqwest::Client,
    url: &str,
    max_bytes: usize,
) -> Result<Vec<u8>, String> {
    let url = url.trim();
    if url.is_empty() {
        return Err("封面地址为空".into());
    }
    if !(url.starts_with("http://") || url.starts_with("https://")) {
        return Err(format!("封面地址不是 http(s)：{}", url));
    }
    let response = client
        .get(url)
        .timeout(ARTWORK_TIMEOUT)
        .send()
        .await
        .map_err(|e| format!("封面请求失败：{}", e))?;
    let status = response.status();
    if !status.is_success() {
        return Err(format!("封面请求失败：HTTP {}", status.as_u16()));
    }
    // 声明长度先校验：超限直接放弃（不下载正文）。
    if let Some(len) = response.content_length() {
        if len > max_bytes as u64 {
            return Err(format!(
                "封面声明长度 {} 字节，超过上限 {} 字节",
                len, max_bytes
            ));
        }
    }
    let bytes = response
        .bytes()
        .await
        .map_err(|e| format!("封面下载中断：{}", e))?;
    if bytes.len() > max_bytes {
        return Err(format!(
            "封面 {} 字节，超过上限 {} 字节",
            bytes.len(),
            max_bytes
        ));
    }
    if bytes.is_empty() {
        return Err("封面内容为空".into());
    }
    if ImageKind::sniff(&bytes).is_none() {
        return Err("封面内容不是有效的 JPEG / PNG".into());
    }
    Ok(bytes.to_vec())
}

/// 把封面写进音频文件（**仅当文件里没有有效封面**）。
///
/// - 已有有效封面 → 保留原有（[`EmbedOutcome::KeptExisting`]），**不覆盖**；
/// - 没有封面 → 走既有标签内核写入（[`EmbedOutcome::Embedded`]）：
///   只改标签区、**不转码**，其他标签原样保留，写后重读校验。
pub fn embed_artwork_if_absent(path: &Path, bytes: &[u8]) -> Result<EmbedOutcome, TagError> {
    if bytes.is_empty() {
        return Err(TagError::Artwork("封面数据为空".into()));
    }
    if bytes.len() > MAX_ARTWORK_BYTES {
        return Err(TagError::Artwork(format!(
            "封面数据 {} 字节，超过 {} 字节上限",
            bytes.len(),
            MAX_ARTWORK_BYTES
        )));
    }
    if ImageKind::sniff(bytes).is_none() {
        return Err(TagError::Artwork(
            "封面数据不是有效的 JPEG / PNG（内容签名不匹配）".into(),
        ));
    }
    // 已有有效封面 → 保留（不覆盖）。
    match tags::read_meta(path) {
        Ok(meta) if meta.has_artwork => return Ok(EmbedOutcome::KeptExisting),
        Ok(_) => {}
        // 读不出来（文件坏了 / 容器不支持）→ 交给写路径报错，不猜。
        Err(e) => return Err(e),
    }
    let b64 = base64::engine::general_purpose::STANDARD.encode(bytes);
    let patch = tags::TagPatch {
        artwork_base64: Some(b64),
        ..Default::default()
    };
    tags::write_tags(path, &patch)?;
    Ok(EmbedOutcome::Embedded)
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG: &[u8] = &[
        0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0xDE, b'A', b'D', 0xBE, b'E', b'F', 1, 2, 3,
    ];
    const JPEG: &[u8] = &[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, b'J', b'F', b'I', b'F', 0, 1, 2, 3];

    #[test]
    fn sniffs_real_image_signatures() {
        assert_eq!(ImageKind::sniff(PNG), Some(ImageKind::Png));
        assert_eq!(ImageKind::sniff(JPEG), Some(ImageKind::Jpeg));
    }

    #[test]
    fn rejects_non_image_payloads() {
        assert_eq!(ImageKind::sniff(b"<html>not an image</html>"), None);
        assert_eq!(ImageKind::sniff(b""), None);
        // 只有 PNG 头但被截断 → 仍然算签名合法（长度够 8 字节即认）。
        assert_eq!(ImageKind::sniff(&PNG[..8]), Some(ImageKind::Png));
        // JPEG 头必须三字节齐全。
        assert_eq!(ImageKind::sniff(&[0xFF, 0xD8]), None);
    }

    #[test]
    fn embed_rejects_bad_payload_before_touching_file() {
        let dir = std::path::PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../.artifacts/tests")
            .join(format!("alger-artwork-bad-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("fake.mp3");
        std::fs::write(&path, b"not audio").unwrap();
        let err = embed_artwork_if_absent(&path, b"<html>").unwrap_err();
        assert!(matches!(err, TagError::Artwork(_)), "坏图必须报封面错误");
        // 文件内容不得被改动。
        assert_eq!(std::fs::read(&path).unwrap(), b"not audio");
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn request_without_url_has_no_url() {
        let request = CoverRequest {
            url: Some("   ".into()),
            album_id: Some(7),
        };
        assert!(!request.has_url());
        let request = CoverRequest {
            url: Some("https://example.invalid/a.jpg".into()),
            album_id: None,
        };
        assert!(request.has_url());
    }
}

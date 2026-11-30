//! 最佳候选解析（`bestAvailable`）：有限延时内并行收集候选，按**可核验**
//! 质量分级择优。
//!
//! 核心纪律：
//! - **质量只看实测**：候选的 `br`/`format` 必须来自 probe（Range 请求 +
//!   字节特征 / 码率识别）；第三方（包括动态音源）声称的 bitrate 一律
//!   不参与分级——「声称 999kbps」不等于无损；
//! - **无损必须有可信字节证明**：仅当探测到 FLAC / WAV / AIFF 的
//!   codec/封装魔数才算无损档；**实测高码率（如 ≥850kbps）或格式未知
//!   都不能把候选晋级无损**——高码率有损（如 24bit/96kHz 的 MP3 做不到，
//!   但假声称常见）与未知格式一律按有损/未知分级；
//! - **完整录音**：估算时长明显短于曲目（试听 / 片段）即丢弃；官方
//!   `free_trial` 与第三方坏链 / 超时只记录原因，**绝不阻断其它候选**；
//! - **用途分流**：`Playback` 候选按 iPhone 官方规格放行
//!   （<https://support.apple.com/en-us/111865>：AAC / MP3 / Apple
//!   Lossless / FLAC / AIFF / WAV），仅排除规格外格式（ogg/opus/webm）；
//!   坏源回退由 AV 层负责，播放候选 **不一律排除 FLAC**；
//!   `Download` 候选只要能保存即可。

use serde::Serialize;

use crate::sources::SourceContext;

/// 解析用途：播放（iPhone 规格内格式）或下载（可保存）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResolvePurpose {
    Playback,
    Download,
}

/// 一个通过探测验证的候选。
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Candidate {
    pub url: String,
    /// 实测码率（bps，0 = 未识别；无损档不依赖该值）。
    pub br: i64,
    /// 实测大小（字节，0 = 未知）。
    pub size: i64,
    /// 实测格式扩展名（空 = 未知）。
    pub format: String,
    pub source: String,
    pub source_label: String,
    /// 是否第三方音源（官方源同分时优先）。
    pub third_party: bool,
}

/// iPhone 官方规格外、原生 AV 层不可解码的格式（播放用途拒绝）。
pub const PLAYBACK_REJECTED_FORMATS: [&str; 3] = ["ogg", "opus", "webm"];

/// 实测无损格式（字节魔数可证：fLaC / RIFF(WAVE) / FORM(AIFF)）。
pub const LOSSLESS_FORMATS: [&str; 4] = ["flac", "wav", "aif", "aiff"];

/// 质量分级（大到小）：3 无损（字节证明）/ 2 高音质有损 / 1 中等 / 0 低或未知。
///
/// 只使用 probe 实测值；**格式证明是无损晋级的唯一通道**。
pub fn quality_tier(c: &Candidate) -> u8 {
    if LOSSLESS_FORMATS.contains(&c.format.as_str()) {
        return 3;
    }
    if c.br >= 260_000 {
        return 2;
    }
    if c.format == "m4a" {
        return 2;
    }
    if c.br >= 160_000 {
        return 1;
    }
    0
}

/// 该候选在指定用途下是否可用（格式门槛）。
pub fn purpose_accepted(c: &Candidate, purpose: ResolvePurpose) -> bool {
    match purpose {
        // 播放：iPhone 官方规格（含 FLAC）放行；仅拒绝规格外格式。
        // 未知格式与坏源由 AV 层回退负责，这里不做一刀切拦截。
        ResolvePurpose::Playback => !PLAYBACK_REJECTED_FORMATS.contains(&c.format.as_str()),
        // 下载：只要能保存即可（格式未知也可，落盘时按内容再猜扩展名）。
        ResolvePurpose::Download => true,
    }
}

/// 完整录音校验：估算时长明显短于曲目 → 试听/片段，丢弃。
///
/// `size` 与 `br` 都实测得出时才估算；估算不足曲目 60% 视为片段。
pub fn is_full_recording(c: &Candidate, ctx: &SourceContext) -> bool {
    const MIN_SONG_MS: i64 = 30_000;
    // FLAC probes return a nominal bitrate, and VBR containers need real duration.
    if ctx.duration_ms < MIN_SONG_MS || c.size <= 0 || c.br <= 0 || c.format != "mp3" {
        return true;
    }
    let estimated_ms = c.size.saturating_mul(8).saturating_mul(1000) / c.br;
    estimated_ms >= ctx.duration_ms.saturating_mul(6) / 10
}

pub fn recording_duration_matches(expected_ms: i64, actual_ms: u64) -> bool {
    if actual_ms == 0 {
        return false;
    }
    if expected_ms <= 0 {
        return true;
    }
    let expected = expected_ms as u64;
    let tolerance = (expected / 10).clamp(1_500, 15_000);
    actual_ms.abs_diff(expected) <= tolerance && actual_ms >= expected.div_ceil(2)
}

/// 择优：按用途过滤 → 完整录音过滤 → 分级（同级：码率 → 官方 → 大小）。
pub fn rank_candidates(mut candidates: Vec<Candidate>, ctx: &SourceContext, purpose: ResolvePurpose) -> Vec<Candidate> {
    candidates.retain(|c| purpose_accepted(c, purpose) && is_full_recording(c, ctx));
    candidates.sort_by(|a, b| {
        quality_tier(b)
            .cmp(&quality_tier(a))
            .then(b.br.cmp(&a.br))
            .then(a.third_party.cmp(&b.third_party))
            .then(b.size.cmp(&a.size))
    });
    candidates
}

pub fn pick_best(candidates: Vec<Candidate>, ctx: &SourceContext, purpose: ResolvePurpose) -> Option<Candidate> {
    rank_candidates(candidates, ctx, purpose).into_iter().next()
}

/// 官方 bounded 请求阶梯：会话档位优先，然后固定核心档
/// `lossless / hires / exhigh / higher / standard`（高 → 低）。
///
/// 三个特殊高档（jymaster / dolby / sky）**不进入核心阶梯**——只在用户
/// 把它们选为会话档位时作为首选项出现；这样 bounded 请求内必然覆盖
/// lossless / hires 与可用低档，不会被特殊档挤出。
pub const OFFICIAL_LADDER_CORE: [&str; 5] = ["lossless", "hires", "exhigh", "higher", "standard"];
/// 官方阶梯最大请求数（有限延时：每档一次请求）。
pub const OFFICIAL_LADDER_MAX: usize = 5;

/// 官方请求阶梯：会话档位优先，核心档按高 → 低补齐（去重、限量）。
pub fn official_ladder(quality: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let push = |out: &mut Vec<String>, level: &str| {
        let level = level.trim().to_ascii_lowercase();
        if !level.is_empty() && !out.contains(&level) {
            out.push(level);
        }
    };
    push(&mut out, quality);
    for level in OFFICIAL_LADDER_CORE {
        push(&mut out, level);
    }
    out.truncate(OFFICIAL_LADDER_MAX);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cand(url: &str, br: i64, size: i64, format: &str, third_party: bool) -> Candidate {
        Candidate {
            url: url.to_string(),
            br,
            size,
            format: format.to_string(),
            source: format!("src-{}", format),
            source_label: format.into(),
            third_party,
        }
    }

    fn ctx() -> SourceContext {
        SourceContext::new(1, "彩虹下面", &["赵雷".to_string()], "", 282_880)
    }

    #[test]
    fn lossless_beats_first_returned_320k() {
        // 先返回的 320k MP3 不应胜出：无损候选（即使后到）必须赢。
        let mp3 = cand("http://x/1.mp3", 320_000, 11_000_000, "mp3", true);
        let flac = cand("http://x/2.flac", 999_000, 30_000_000, "flac", true);
        let got = pick_best(vec![mp3.clone(), flac.clone()], &ctx(), ResolvePurpose::Download).unwrap();
        assert_eq!(got.format, "flac");
        // 先返回的无损 vs 后到的 320k：同样是无损胜。
        let got = pick_best(vec![flac, mp3], &ctx(), ResolvePurpose::Download).unwrap();
        assert_eq!(got.format, "flac");
    }

    #[test]
    fn big_claimed_bitrate_is_not_lossless_proof() {
        // 声称/实测 128k MP3：按实测分级，不得进入无损档。
        let claimed = cand("http://x/a.mp3", 128_000, 4_500_000, "mp3", true);
        assert_eq!(quality_tier(&claimed), 0);
        // 实测 999k（FLAC 探测值）但格式未知：仍不得晋级无损。
        let unknown = cand("http://x/b.bin", 999_000, 30_000_000, "", true);
        assert_ne!(quality_tier(&unknown), 3);
        // 字节证明（fLaC）才是无损档。
        let flac = cand("http://x/c.flac", 999_000, 30_000_000, "flac", true);
        assert_eq!(quality_tier(&flac), 3);
        // 高码率有损（24bit 之类的高 kbps MP3 容器）不因实测码率高晋级。
        let hot_mp3 = cand("http://x/d.mp3", 900_000, 30_000_000, "mp3", true);
        assert_ne!(quality_tier(&hot_mp3), 3);
    }

    #[test]
    fn preview_recording_is_discarded() {
        // 282.88s 的歌：320kbps 完整约 11.3MB；1MB → 约 26s，试听片段，丢弃。
        let preview = cand("http://x/short.mp3", 320_000, 1_000_000, "mp3", true);
        assert!(!is_full_recording(&preview, &ctx()));
        let full = cand("http://x/full.mp3", 320_000, 11_300_000, "mp3", true);
        assert!(is_full_recording(&full, &ctx()));
        // 只剩片段候选时没有可选项。
        assert!(
            pick_best(vec![preview], &ctx(), ResolvePurpose::Download).is_none()
        );
        // 片段 + 完整：完整者胜。
        let picked = pick_best(
            vec![
                cand("http://x/short.mp3", 320_000, 1_000_000, "mp3", true),
                cand("http://x/full128.mp3", 128_000, 4_500_000, "mp3", true),
            ],
            &ctx(),
            ResolvePurpose::Download,
        )
        .unwrap();
        assert_eq!(picked.url, "http://x/full128.mp3");
    }

    #[test]
    fn playback_allows_flac_but_rejects_out_of_spec_formats() {
        // 播放用途：iPhone 官方规格含 FLAC → 无损 FLAC 胜出（AV 层管坏源回退）。
        let flac = cand("http://x/1.flac", 999_000, 30_000_000, "flac", true);
        let mp3 = cand("http://x/2.mp3", 320_000, 11_300_000, "mp3", true);
        let got = pick_best(vec![flac.clone(), mp3.clone()], &ctx(), ResolvePurpose::Playback).unwrap();
        assert_eq!(got.format, "flac");
        // 规格外格式（ogg/opus/webm）播放用途拒绝，即使码率更高。
        let ogg = cand("http://x/3.ogg", 500_000, 17_000_000, "ogg", true);
        let got = pick_best(vec![ogg, mp3.clone()], &ctx(), ResolvePurpose::Playback).unwrap();
        assert_eq!(got.format, "mp3");
        // 下载用途：FLAC 可保存，同样胜出。
        let got = pick_best(vec![flac, mp3], &ctx(), ResolvePurpose::Download).unwrap();
        assert_eq!(got.format, "flac");
    }

    #[test]
    fn official_wins_ties_over_third_party() {
        let third = cand("http://x/t.mp3", 320_000, 11_300_000, "mp3", true);
        let official = cand("http://x/o.mp3", 320_000, 11_300_000, "mp3", false);
        let got = pick_best(vec![third, official.clone()], &ctx(), ResolvePurpose::Playback).unwrap();
        assert!(!got.third_party);
    }

    #[test]
    fn official_ladder_is_bounded_and_covers_core_levels() {
        for session in ["standard", "higher", "exhigh", "lossless", "jymaster", "sky"] {
            let ladder = official_ladder(session);
            assert_eq!(ladder.len(), OFFICIAL_LADDER_MAX, "session={}", session);
            assert_eq!(ladder[0], session, "会话档位优先");
            assert!(ladder.contains(&"lossless".to_string()), "必须含 lossless：{}", session);
            assert!(ladder.contains(&"hires".to_string()), "必须含 hires：{}", session);
            assert!(
                ladder.contains(&"higher".to_string()) || ladder.contains(&"standard".to_string()),
                "必须含可用低档：{}",
                session
            );
            // 特殊高档不占用核心档名额（除非它就是会话档）。
            for special in ["dolby", "sky"] {
                if session != special {
                    assert!(!ladder.contains(&special.to_string()), "特殊档 {} 不得挤出核心档", special);
                }
            }
        }
        // 去重：会话档即核心档时只占一个名额。
        let ladder = official_ladder("lossless");
        assert_eq!(ladder.iter().filter(|l| *l == "lossless").count(), 1);
    }
}

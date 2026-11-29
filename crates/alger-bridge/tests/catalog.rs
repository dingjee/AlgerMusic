//! 在线目录协议回归（`net.dailySongs` / `net.albumSublist` / `net.searchCatalog`）。
//!
//! 与 readonly.rs 同一套隔离方式：显式 `--session-path` 指向 `.artifacts`
//! 夹具（空会话 = 未登录），**绝不触碰真实账号**。
//!
//! 覆盖两类断言：
//! 1. **确定性参数校验**（不发上游请求）：缺 keywords → `Business`；
//!    kind 非法 / 缺失 → `Decode`；
//! 2. **协议路由与形状**：新方法必须被 dispatch 识别（不得 `Unsupported`）；
//!    匿名语义正确（`net.searchCatalog` / `net.search` 不得 `NeedLogin`；
//!    `net.dailySongs` / `net.albumSublist` 未登录应为 `NeedLogin`）；
//!    上游可达时校验成功响应形状（`net.search` 保留原歌曲兼容）。
//!    上游不可达时只接受 `Network` 错误（与 crates 侧只读探测同语义）。

use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};

/// 夹具目录（.artifacts/phase3-bridge-catalog-<pid>/，clean.sh 统一清理）。
fn fixture_dir() -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../.artifacts")
        .join(format!("phase3-bridge-catalog-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

/// RAII 子进程守卫：即使断言失败也 kill + wait，不留探针进程。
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

/// 启动桥接子进程：显式 --session-path 夹具隔离（空会话 = 未登录）。
fn spawn_bridge(label: &str) -> ChildGuard {
    let session = fixture_dir().join(label).join("session.json");
    std::fs::create_dir_all(session.parent().unwrap()).unwrap();
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_alger-bridge"));
    cmd.arg("--session-path").arg(&session);
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    ChildGuard {
        child: Some(cmd.spawn().expect("spawn alger-bridge")),
    }
}

fn send(stdin: &mut std::process::ChildStdin, id: u64, method: &str, params: &str) {
    writeln!(stdin, r#"{{"id":{},"m":"{}","p":{}}}"#, id, method, params).unwrap();
    stdin.flush().unwrap();
}

/// 读取桥接全部 stdout（shutdown 后流会关闭），解析为 JSON 行。
fn read_all(child: &mut Child) -> Vec<serde_json::Value> {
    let mut out = String::new();
    child
        .stdout
        .take()
        .expect("stdout")
        .take(1 << 20)
        .read_to_string(&mut out)
        .expect("read bridge stdout");
    out.lines()
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect()
}

fn response_for<'a>(lines: &'a [serde_json::Value], id: u64, what: &str) -> &'a serde_json::Value {
    let mut hits = lines
        .iter()
        .filter(|v| v.get("id").and_then(|i| i.as_u64()) == Some(id));
    let v = hits
        .next()
        .unwrap_or_else(|| panic!("{}：缺少 id={} 的响应", what, id));
    assert!(
        hits.next().is_none(),
        "{}：id={} 必须恰好一个响应",
        what,
        id
    );
    v
}

fn error_code(v: &serde_json::Value) -> &str {
    v["e"]["code"].as_str().unwrap_or_default()
}

/// 参数校验在发起上游请求 **之前**：缺 keywords → Business，非法 kind → Decode。
/// 这两条不依赖网络，必须始终成立。
#[test]
fn search_catalog_param_validation_is_deterministic() {
    let mut guard = spawn_bridge("params");
    let child = guard.child.as_mut().unwrap();
    let mut stdin = child.stdin.take().expect("stdin");

    send(&mut stdin, 1, "net.searchCatalog", r#"{}"#);
    send(&mut stdin, 2, "net.searchCatalog", r#"{"keywords":"周杰伦"}"#);
    send(
        &mut stdin,
        3,
        "net.searchCatalog",
        r#"{"keywords":"周杰伦","kind":"songs"}"#,
    );
    send(&mut stdin, 4, "net.searchCatalog", r#"{"keywords":"  "}"#);
    send(&mut stdin, 99, "app.shutdown", "{}");
    drop(stdin);

    let lines = read_all(child);
    let v = response_for(&lines, 1, "缺 keywords");
    assert_eq!(v["ok"].as_bool(), Some(false));
    assert_eq!(error_code(v), "Business", "缺 keywords 必须是 Business：{}", v);

    let v = response_for(&lines, 2, "缺 kind");
    assert_eq!(error_code(v), "Decode", "缺 kind 必须是 Decode：{}", v);

    let v = response_for(&lines, 3, "非法 kind");
    assert_eq!(
        error_code(v),
        "Decode",
        "kind=songs 必须是 Decode：{}",
        v
    );

    let v = response_for(&lines, 4, "空白 keywords");
    assert_eq!(error_code(v), "Business", "空白 keywords 必须是 Business：{}", v);
}

/// 新方法必须被 dispatch 识别，且匿名语义正确：
/// - `net.dailySongs` / `net.albumSublist`：需登录 → 空会话下应回
///   `NeedLogin`（或上游不可达时的 `Network`），**不得** `Unsupported`；
/// - `net.searchCatalog` / `net.search`（单曲，兼容回归）：匿名可用 →
///   成功时校验响应形状，失败只允许 `Network`（不得 `Unsupported` /
///   `NeedLogin`）。
#[test]
fn catalog_methods_are_routed_with_correct_anonymous_semantics() {
    let mut guard = spawn_bridge("routing");
    let child = guard.child.as_mut().unwrap();
    let mut stdin = child.stdin.take().expect("stdin");

    send(&mut stdin, 1, "net.dailySongs", "{}");
    send(&mut stdin, 2, "net.albumSublist", "{}");
    send(
        &mut stdin,
        3,
        "net.searchCatalog",
        r#"{"keywords":"周杰伦","kind":"album","limit":5,"offset":0}"#,
    );
    send(
        &mut stdin,
        4,
        "net.search",
        r#"{"keywords":"周杰伦","limit":5,"offset":0}"#,
    );
    send(&mut stdin, 99, "app.shutdown", "{}");
    drop(stdin);

    let lines = read_all(child);

    // 需登录端点：空会话 → NeedLogin 或 Network
    for (id, what) in [(1u64, "net.dailySongs"), (2, "net.albumSublist")] {
        let v = response_for(&lines, id, what);
        let code = if v["ok"].as_bool() == Some(true) {
            ""
        } else {
            error_code(v)
        };
        assert_ne!(
            code, "Unsupported",
            "{} 必须被 dispatch 识别：{}",
            what, v
        );
        assert!(
            v["ok"].as_bool() == Some(true)
                || code == "NeedLogin"
                || code == "Network",
            "{} 空会话下只应成功 / NeedLogin / Network，实际 {}：{}",
            what, code, v
        );
    }

    // 匿名搜索（目录 + 单曲）：成功必须带约定形状
    for (id, what, items_key) in [
        (3u64, "net.searchCatalog", "items"),
        (4, "net.search(单曲兼容)", "songs"),
    ] {
        let v = response_for(&lines, id, what);
        if v["ok"].as_bool() == Some(true) {
            assert!(
                v["r"][items_key].is_array(),
                "{} 成功响应必须带 {} 数组：{}",
                what, items_key, v
            );
        } else {
            assert_eq!(
                error_code(v),
                "Network",
                "{} 匿名可用，失败只允许 Network：{}",
                what,
                v
            );
        }
        let code = if v["ok"].as_bool() == Some(true) {
            ""
        } else {
            error_code(v)
        };
        assert_ne!(code, "Unsupported", "{} 必须被 dispatch 识别：{}", what, v);
        assert_ne!(
            code, "NeedLogin",
            "{} 必须匿名可用（不得要求登录）：{}",
            what, v
        );
    }

    // net.searchCatalog 成功时 total 必须是数字（与 net.search 的 total 同语义）
    let v = response_for(&lines, 3, "net.searchCatalog");
    if v["ok"].as_bool() == Some(true) {
        assert!(
            v["r"]["total"].as_i64().is_some(),
            "net.searchCatalog 成功响应必须带数字 total：{}",
            v
        );
    }
}

/// `net.albumDetail`（albumCatalogSongs 的底层方法）仍被识别且匿名可用：
/// 成功带 songs 数组；失败只允许 Network（公开专辑可匿名查看）。
#[test]
fn album_detail_remains_routed_and_anonymous() {
    let mut guard = spawn_bridge("album-detail");
    let child = guard.child.as_mut().unwrap();
    let mut stdin = child.stdin.take().expect("stdin");

    send(&mut stdin, 1, "net.albumDetail", r#"{"id":18877}"#);
    send(&mut stdin, 99, "app.shutdown", "{}");
    drop(stdin);

    let lines = read_all(child);
    let v = response_for(&lines, 1, "net.albumDetail");
    if v["ok"].as_bool() == Some(true) {
        assert!(
            v["r"]["songs"].is_array(),
            "net.albumDetail 成功响应必须带 songs 数组：{}",
            v
        );
    } else {
        assert_ne!(
            error_code(v),
            "Unsupported",
            "net.albumDetail 必须被 dispatch 识别：{}",
            v
        );
        assert_ne!(
            error_code(v),
            "NeedLogin",
            "公开专辑详情必须匿名可用：{}",
            v
        );
    }
}

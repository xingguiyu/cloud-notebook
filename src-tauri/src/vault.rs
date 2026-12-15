//! 笔记库在桌面外壳（Tauri）里的入口：笔记库放在哪、把界面的调用转给共用核心、监听文件变化、给网页供图。
//! 真正读写文件的逻辑在共用核心 `cn_core::library`，原生 iPhone / Mac 版用的是同一份。

use cn_core::library::{self, Entry, TrashItem};
pub use cn_core::library::{move_to_trash, mtime, percent_decode};
use serde::Serialize;
use std::fs;
use std::path::PathBuf;
use tauri::{AppHandle, Manager};

fn config_file(app: &AppHandle) -> Result<PathBuf, String> {
    Ok(app
        .path()
        .app_config_dir()
        .map_err(|e| e.to_string())?
        .join("vault.json"))
}

fn default_root(app: &AppHandle) -> Result<PathBuf, String> {
    Ok(app
        .path()
        .document_dir()
        .map_err(|e| e.to_string())?
        .join("Cloud Notebook"))
}

/// 放进 iCloud 时笔记库的位置：
/// 有应用自己的 iCloud 容器（iPhone 版运行过）就用它，iPhone、iPad、Mac 共用一份；
/// 没有就退回 iCloud 云盘里的普通文件夹，那只能在几台 Mac 之间同步。
fn icloud_root(app: &AppHandle) -> Result<PathBuf, String> {
    if let Some(dir) = crate::icloud::documents() {
        return Ok(dir);
    }
    Ok(app
        .path()
        .home_dir()
        .map_err(|e| e.to_string())?
        .join("Library/Mobile Documents/com~apple~CloudDocs/Cloud Notebook"))
}

/// 笔记库根目录：用户选过就用配置里的，否则是「文稿/Cloud Notebook」
pub fn root(app: &AppHandle) -> Result<PathBuf, String> {
    // iPhone / iPad：能用 iCloud 就放在应用的 iCloud 容器里，和其它设备是同一份；
    // 不能用（没登录 iCloud、关了 iCloud 云盘）就放在应用自己的目录，只在本机。
    // 不看配置文件里记的路径：容器和应用目录的绝对路径重装后会变。
    #[cfg(target_os = "ios")]
    {
        let dir = match crate::icloud::documents() {
            Some(d) => d,
            None => default_root(app)?,
        };
        if !dir.exists() {
            fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        }
        return Ok(dir);
    }
    #[cfg(not(target_os = "ios"))]
    {
    let dir = fs::read_to_string(config_file(app)?)
        .ok()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
        .and_then(|v| v["root"].as_str().map(PathBuf::from))
        .map_or_else(|| default_root(app), Ok)?;
    if !dir.exists() {
        fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        // 手机上笔记一般从云端同步下来，不放使用指南（否则第一次同步会和电脑上的同名笔记冲突）
        #[cfg(desktop)]
        crate::guide::install(&dir, crate::i18n::current())?;
    }
    Ok(dir)
    }
}

#[derive(Serialize)]
pub struct VaultInfo {
    root: String,
    icloud: String,
    icloud_available: bool,
    /// iCloud 位置是应用自己的容器（和 iPhone 共用），而不是 iCloud 云盘里的普通文件夹
    icloud_shared: bool,
}

#[tauri::command]
pub async fn vault_info(app: AppHandle) -> Result<VaultInfo, String> {
    let icloud = icloud_root(&app)?;
    Ok(VaultInfo {
        root: root(&app)?.to_string_lossy().into(),
        icloud_available: crate::icloud::documents().is_some() || icloud.parent().is_some_and(|p| p.exists()),
        icloud_shared: crate::icloud::documents().is_some(),
        icloud: icloud.to_string_lossy().into(),
    })
}

/// 切换笔记库位置。`move_notes` 为真时把现有笔记一起搬过去。
/// 文件监听绑定在旧目录上，切换后重启应用。
#[tauri::command]
pub async fn vault_set_root(app: AppHandle, path: String, move_notes: bool) -> Result<(), String> {
    let old = root(&app)?;
    let new = PathBuf::from(&path);
    if new == old {
        return Ok(());
    }
    if new.starts_with(&old) {
        return Err("新位置不能在当前笔记库里面".into());
    }
    fs::create_dir_all(&new).map_err(|e| e.to_string())?;
    if move_notes {
        use tauri::Emitter;
        // 旧位置在 iCloud 里时，先让系统把只在云端的文件一起下载，复制时就不用一个一个等
        crate::icloud::download_tree(&old);
        let total = library::count_files(&old);
        let mut done = 0usize;
        let _ = app.emit("vault-move", (done, total));
        library::copy_dir(&old, &new, &mut || {
            done += 1;
            let _ = app.emit("vault-move", (done, total));
        })?;
    }
    let cfg = config_file(&app)?;
    fs::create_dir_all(cfg.parent().unwrap()).map_err(|e| e.to_string())?;
    fs::write(cfg, serde_json::json!({ "root": path }).to_string()).map_err(|e| e.to_string())?;
    app.restart()
}

/// 复制而不是移动：旧目录原样保留，避免跨卷移动失败时丢笔记；已存在的同名文件不覆盖
#[tauri::command]
pub async fn vault_tree(app: AppHandle) -> Result<Vec<Entry>, String> {
    Ok(library::tree(&root(&app)?))
}

#[tauri::command]
pub async fn vault_read(app: AppHandle, path: String) -> Result<String, String> {
    library::read(&root(&app)?, &path)
}

/// 一次读多篇笔记：启动时用，避免每篇一次 IPC 往返。读不到的跳过。
#[tauri::command]
pub async fn vault_read_many(app: AppHandle, paths: Vec<String>) -> Result<std::collections::HashMap<String, String>, String> {
    Ok(library::read_many(&root(&app)?, &paths))
}

#[tauri::command]
pub async fn vault_write(app: AppHandle, path: String, content: String) -> Result<(), String> {
    library::write(&root(&app)?, &path, &content)
}

#[tauri::command]
pub async fn vault_mkdir(app: AppHandle, path: String) -> Result<(), String> {
    library::mkdir(&root(&app)?, &path)
}

#[tauri::command]
pub async fn vault_rename(app: AppHandle, from: String, to: String) -> Result<(), String> {
    library::rename(&root(&app)?, &from, &to)?;
    crate::cloud::renamed(&app, &from, &to);
    crate::docs_cmd::moved(&app, &from, &to);
    Ok(())
}

#[tauri::command]
pub async fn vault_trash(app: AppHandle, path: String) -> Result<(), String> {
    library::trash(&root(&app)?, &path)
}

#[tauri::command]
pub async fn vault_trash_list(app: AppHandle) -> Result<Vec<TrashItem>, String> {
    Ok(library::trash_list(&root(&app)?))
}

#[tauri::command]
pub async fn vault_restore(app: AppHandle, id: String, path: String) -> Result<String, String> {
    library::restore(&root(&app)?, &id, &path)
}

#[tauri::command]
pub async fn vault_delete_forever(app: AppHandle, id: String) -> Result<(), String> {
    library::delete_forever(&root(&app)?, &id)
}

#[tauri::command]
pub async fn vault_empty_trash(app: AppHandle) -> Result<(), String> {
    library::empty_trash(&root(&app)?)
}

/// 从访达拖入的图片：复制一份到笔记同级的 `assets/`，返回相对路径
#[tauri::command]
pub async fn vault_import_image(app: AppHandle, note: String, source: String) -> Result<String, String> {
    library::import_image(&root(&app)?, &note, &PathBuf::from(source))
}

/// 保存粘贴的图片。图片字节走原始请求体，笔记路径和扩展名放在请求头里。
#[tauri::command]
pub fn vault_save_image(app: AppHandle, request: tauri::ipc::Request) -> Result<String, String> {
    let tauri::ipc::InvokeBody::Raw(bytes) = request.body() else {
        return Err("需要原始图片数据".into());
    };
    let header = |k: &str| {
        request
            .headers()
            .get(k)
            .and_then(|v| v.to_str().ok())
            .map(percent_decode)
            .ok_or(format!("缺少 {k}"))
    };
    library::save_image(&root(&app)?, &header("x-note")?, &header("x-ext")?, bytes)
}

#[tauri::command]
pub async fn index_snapshot(app: AppHandle) -> Result<Option<cn_core::index::Snapshot>, String> {
    Ok(cn_core::index::snapshot(&root(&app)?.to_string_lossy()))
}

/// 全文搜索正文。标题和文件名的匹配由界面自己做（它手里有最新的内容）。
#[tauri::command]
pub async fn index_search(query: String) -> Result<Vec<cn_core::index::Hit>, String> {
    cn_core::index::find(&query)
}

/// `vault://localhost/<相对路径>`：让编辑器里的相对图片路径能直接显示
/// `origin` 是发起请求的页面。应用自己的页面用脚本读图片（内嵌进导出的 HTML、发给 AI）属于跨源请求，
/// 要在响应里点名允许，否则浏览器不把内容交给脚本；别的来源一律不给。
pub fn serve(app: &AppHandle, uri_path: &str, origin: Option<&str>) -> tauri::http::Response<Vec<u8>> {
    let rel = percent_decode(uri_path.trim_start_matches('/'));
    let not_found = || {
        tauri::http::Response::builder()
            .status(404)
            .body(Vec::new())
            .unwrap()
    };
    let Ok(r) = root(app) else {
        return not_found();
    };
    let Ok(p) = library::resolve(&r, &rel) else {
        return not_found();
    };
    // 走本地副本：没变过的图片不用每次等 iCloud 下载
    let Ok(bytes) = crate::index::read_cached(&r.to_string_lossy(), &rel, &p) else {
        return not_found();
    };
    let mime = match p
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .as_deref()
    {
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("svg") => "image/svg+xml",
        _ => "application/octet-stream",
    };
    // 这里只供图片用。SVG 里可以带脚本：万一被当成页面直接打开，用沙盒和「什么都不许加载」的策略让它跑不起来
    let mut response = tauri::http::Response::builder();
    if let Some(o) = origin.filter(|o| APP_ORIGINS.contains(o)) {
        response = response.header("Access-Control-Allow-Origin", o).header("Vary", "Origin");
    }
    response
        .header("Content-Type", mime)
        .header("X-Content-Type-Options", "nosniff")
        // 图片文件可能被替换（同步、外部编辑、指南更新）：让界面每次都来问，不用内存里的旧图
        .header("Cache-Control", "no-cache")
        .header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; sandbox")
        .body(bytes)
        .unwrap()
}

/// 应用主窗口的来源（macOS / Linux 是 tauri://localhost，Windows 是 http(s)://tauri.localhost）
const APP_ORIGINS: [&str; 3] = ["tauri://localhost", "http://tauri.localhost", "https://tauri.localhost"];

/// 监听笔记库目录，外部有改动（其他编辑器、同步盘、Git）时通知前端刷新。
/// 去抖 300ms，合并一次保存产生的多个文件系统事件。
pub fn watch(app: &AppHandle) -> Result<(), String> {
    use notify_debouncer_mini::{new_debouncer, notify::RecursiveMode};
    use tauri::Emitter;

    let dir = root(app)?;
    // 笔记库在 iCloud 里：把还只在云端的文件都叫下来，下载好一个，下面的监听就通知界面一次
    let cloud_dir = dir.clone();
    std::thread::spawn(move || crate::icloud::download_all(&cloud_dir));
    let handle = app.clone();
    let mut seen = std::collections::HashMap::new();
    let mut debouncer = new_debouncer(std::time::Duration::from_millis(300), move |res| {
        if let Ok(events) = res {
            let events: Vec<notify_debouncer_mini::DebouncedEvent> = events;
            events.iter().for_each(|e| crate::icloud::fetch_if_placeholder(&e.path));
            // 只改了元数据（iCloud、Spotlight、备份软件给文件打标记）的事件不算变化：
            // 否则每次同步读完文件又被通知「变了」，同步就一轮接一轮停不下来
            let events: Vec<_> = events.into_iter().filter(|e| library::really_changed(&mut seen, &e.path)).collect();
            // 废纸篓和历史版本里的变化不用刷新
            if events
                .iter()
                .any(|e| !e.path.components().any(|c| c.as_os_str() == ".trash" || c.as_os_str() == ".history"))
            {
                let _ = handle.emit("vault-changed", ());
            }
        }
    })
    .map_err(|e| e.to_string())?;
    debouncer
        .watcher()
        .watch(&dir, RecursiveMode::Recursive)
        .map_err(|e| e.to_string())?;
    // 监听要伴随整个应用生命周期
    std::mem::forget(debouncer);
    Ok(())
}

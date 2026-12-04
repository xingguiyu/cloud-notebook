//! 应用自己的 iCloud 容器：iPhone、iPad、Mac 共用同一个笔记库，由系统负责同步。
//!
//! - iPhone / iPad：应用带 iCloud 权限，向系统要容器的位置（没登录 iCloud 或关了 iCloud 云盘时要不到）。
//! - Mac：官方安装包不带 iCloud 权限，但容器在本机就是一个普通文件夹
//!   `~/Library/Mobile Documents/iCloud~com~qxsclass~cloudnotebook`，直接读写即可，系统照常同步。
//!   这个文件夹要等任意一台设备上带权限的应用（也就是 iPhone 版）运行过一次才会出现。

use std::path::{Path, PathBuf};

pub const CONTAINER: &str = "iCloud.com.qxsclass.cloudnotebook";
/// 容器在 Mac 文件系统里的目录名（系统把标识符里的点换成波浪号）
#[cfg(not(target_os = "ios"))]
const FOLDER: &str = "iCloud~com~qxsclass~cloudnotebook";

/// 容器里放笔记的目录（`Documents` 是系统约定：只有这里的内容会出现在「文件」应用和访达里）。
/// 要不到容器时返回 None。iPhone 上第一次调用可能要等系统一两秒，不能在主线程上调。
#[cfg(target_os = "ios")]
pub fn documents() -> Option<PathBuf> {
    use objc2_foundation::{NSFileManager, NSString};
    use std::sync::OnceLock;
    static DIR: OnceLock<Option<PathBuf>> = OnceLock::new();
    DIR.get_or_init(|| {
        let id = NSString::from_str(CONTAINER);
        let url = NSFileManager::defaultManager().URLForUbiquityContainerIdentifier(Some(&id))?;
        let path = url.path()?.to_string();
        Some(PathBuf::from(path).join("Documents"))
    })
    .clone()
}

#[cfg(not(target_os = "ios"))]
pub fn documents() -> Option<PathBuf> {
    let dir = dirs::home_dir()?.join("Library/Mobile Documents").join(FOLDER);
    dir.is_dir().then(|| dir.join("Documents"))
}

/// 路径在应用的 iCloud 容器里
pub fn contains(path: &Path) -> bool {
    documents().is_some_and(|d| path.starts_with(d))
}

/// 还只在云端的文件，系统在本地放一个 `.名字.icloud` 占位文件；返回它对应的真实文件名
pub fn placeholder_target(name: &str) -> Option<&str> {
    name.strip_prefix('.')?.strip_suffix(".icloud").filter(|s| !s.is_empty())
}

/// 让系统把这个目录下还在云端的文件都下载下来（只是发起，不等下载完；下载好之后文件监听会收到变化）。
/// 笔记库不在 iCloud 里时什么都不做。
pub fn download_all(root: &Path) {
    if !contains(root) {
        return;
    }
    download_tree(root);
}

/// 同上，但不管目录在不在应用的容器里。搬笔记库时用：旧位置可能在 iCloud 云盘的别处
/// （比如开了「桌面与文稿」同步的文稿文件夹），里面的文件多半只在云端，要先叫下来才能复制。
/// 对不在 iCloud 里的文件，系统直接忽略这个请求。
pub fn download_tree(root: &Path) {
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().to_string();
            let path = match placeholder_target(&name) {
                Some(real) => dir.join(real),
                None => e.path(),
            };
            if e.file_type().is_ok_and(|t| t.is_dir()) {
                stack.push(path);
            } else {
                start_download(&path);
            }
        }
    }
}

/// 其它设备新建的文件先以占位文件的形式出现：见到占位文件就把真文件叫下来
pub fn fetch_if_placeholder(path: &Path) {
    let Some(name) = path.file_name().and_then(|n| n.to_str()) else { return };
    if let (Some(real), Some(dir)) = (placeholder_target(name), path.parent()) {
        start_download(&dir.join(real));
    }
}

#[cfg(any(target_os = "ios", target_os = "macos"))]
fn start_download(path: &Path) {
    use objc2_foundation::{NSFileManager, NSString, NSURL};
    let Some(p) = path.to_str() else { return };
    let url = NSURL::fileURLWithPath(&NSString::from_str(p));
    // 已经在本地的文件，这个调用什么都不做
    let _ = NSFileManager::defaultManager().startDownloadingUbiquitousItemAtURL_error(&url);
}

#[cfg(not(any(target_os = "ios", target_os = "macos")))]
fn start_download(_path: &Path) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn placeholder_names() {
        assert_eq!(placeholder_target(".计划.md.icloud"), Some("计划.md"));
        assert_eq!(placeholder_target(".a.png.icloud"), Some("a.png"));
        assert_eq!(placeholder_target("计划.md"), None);
        assert_eq!(placeholder_target(".hidden"), None);
        assert_eq!(placeholder_target("..icloud"), None);
        assert_eq!(placeholder_target("a.icloud"), None);
    }
}

//! 笔记库：一个普通文件夹，子文件夹即分组，每篇笔记是一个 .md 文件。
//! Markdown 原文是唯一真相，任何编辑器、Git、同步盘都能直接读。
//!
//! 这里的函数只认一个笔记库根目录，不知道自己跑在哪个外壳里：
//! 桌面版（Tauri，`src-tauri/src/vault.rs`）和原生版（Swift，经 `ffi.rs`）用的是同一份。

use serde::Serialize;
use std::fs;
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

#[derive(Serialize)]
pub struct Entry {
    /// 相对笔记库根目录的路径，统一用 `/` 分隔
    path: String,
    name: String,
    is_dir: bool,
    modified: u64,
    /// 创建时间（毫秒）；拿不到就是 0
    #[serde(default)]
    created: u64,
    children: Vec<Entry>,
}

/// 目录下的文件个数（搬笔记库时算进度用）
pub fn count_files(dir: &Path) -> usize {
    let Ok(entries) = fs::read_dir(dir) else { return 0 };
    entries.flatten().map(|e| if e.path().is_dir() { count_files(&e.path()) } else { 1 }).sum()
}

/// 复制整个目录，已经存在的文件不覆盖（所以中途断了可以重来，接着复制剩下的）。
/// 每个文件先写到临时名字再改名：只在云端的文件要等系统下载，可能很慢，
/// 中途退出不能在新位置留下半个文件——下次会把它当成「已经有了」跳过。
pub fn copy_dir(from: &Path, to: &Path, each: &mut dyn FnMut()) -> Result<(), String> {
    for e in fs::read_dir(from).map_err(|e| e.to_string())?.flatten() {
        let src = e.path();
        let name = e.file_name();
        let dst = to.join(&name);
        if src.is_dir() {
            fs::create_dir_all(&dst).map_err(|e| e.to_string())?;
            copy_dir(&src, &dst, each)?;
            continue;
        }
        // 访达的 .DS_Store、资源分叉 ._xxx、iCloud 的占位文件都不是笔记库的内容，不搬；
        // iCloud 容器也不让写 .DS_Store（Operation not permitted）
        let plain = name.to_string_lossy();
        if plain == ".DS_Store" || plain.starts_with("._") || crate::icloud::placeholder_target(&plain).is_some() {
            each();
            continue;
        }
        if !dst.exists() {
            let part = to.join(format!(".{plain}.cn-part"));
            // 只复制内容（读出来再写）：fs::copy 会连扩展属性一起带过去，
            // 从 iCloud 云盘里拿出来的文件带着系统的同步标记，带进另一个容器会被拒绝
            let copied = fs::read(&src).and_then(|data| fs::write(&part, data)).and_then(|_| fs::rename(&part, &dst));
            if let Err(err) = copied {
                let _ = fs::remove_file(&part);
                return Err(format!("{}: {err}", src.display()));
            }
        }
        each();
    }
    Ok(())
}

/// 把前端传来的相对路径解析到笔记库内，拒绝 `..` 和绝对路径
pub fn resolve(root: &Path, rel: &str) -> Result<PathBuf, String> {
    let rel = Path::new(rel);
    if rel.components().any(|c| !matches!(c, Component::Normal(_))) {
        return Err("非法路径".into());
    }
    if rel.as_os_str().is_empty() {
        return Ok(root.to_path_buf());
    }
    // 路径上有符号链接就拒绝：它可能指到笔记库外面
    crate::docs::no_symlinks(root, &rel.to_string_lossy())
}

fn walk(base: &Path, dir: &Path) -> Vec<Entry> {
    let Ok(read) = fs::read_dir(dir) else {
        return vec![];
    };
    let mut out: Vec<Entry> = read
        .flatten()
        .filter_map(|e| {
            let p = e.path();
            let name = e.file_name().to_string_lossy().to_string();
            // assets 是笔记图片目录，不当作分组显示
            // 符号链接不显示也不进入：可能指到库外面，也可能成环
            if name.starts_with('.') || (name == "assets" && p.is_dir()) || p.is_symlink() {
                return None;
            }
            let is_dir = p.is_dir();
            if !is_dir && p.extension().and_then(|x| x.to_str()) != Some("md") {
                return None;
            }
            let meta = e.metadata().ok();
            let ms = |t: Option<std::time::SystemTime>| t.and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map_or(0, |d| d.as_millis() as u64);
            let modified = ms(meta.as_ref().and_then(|m| m.modified().ok()));
            let created = ms(meta.as_ref().and_then(|m| m.created().ok()));
            Some(Entry {
                path: p
                    .strip_prefix(base)
                    .unwrap()
                    .to_string_lossy()
                    .replace('\\', "/"),
                children: if is_dir { walk(base, &p) } else { vec![] },
                name,
                is_dir,
                modified,
                created,
            })
        })
        .collect();
    out.sort_by(|a, b| b.is_dir.cmp(&a.is_dir).then(a.name.cmp(&b.name)));
    out
}

pub fn tree(r: &Path) -> Vec<Entry> {
    let tree = walk(r, r);
    fn files(es: &[Entry], out: &mut Vec<String>) {
        for e in es {
            if e.is_dir {
                files(&e.children, out)
            } else {
                out.push(e.path.clone())
            }
        }
    }
    let mut paths = vec![];
    files(&tree, &mut paths);
    if let Ok(json) = serde_json::to_string(&tree) {
        crate::index::save_tree(&r.to_string_lossy(), &json, &paths);
    }
    tree
}

pub fn mtime(p: &Path) -> u64 {
    fs::metadata(p)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_millis() as u64)
}

pub fn read(r: &Path, path: &str) -> Result<String, String> {
    let abs = resolve(r, path)?;
    let bytes = crate::index::read_cached(&r.to_string_lossy(), path, &abs).map_err(|e| e.to_string())?;
    String::from_utf8(bytes).map_err(|e| e.to_string())
}

/// 一次读多篇笔记：启动时用，避免每篇一次 IPC 往返。读不到的跳过。
pub fn read_many(r: &Path, paths: &[String]) -> std::collections::HashMap<String, String> {
    // 并行读：iCloud 只在云端的文件要先下载，一篇慢不拖累其它篇
    let read: Vec<(String, u64, String)> = std::thread::scope(|s| {
        let handles: Vec<_> = paths
            .chunks(paths.len().div_ceil(8).max(1))
            .map(|chunk| {
                let root = r.to_string_lossy().to_string();
                s.spawn(move || {
                    let mut got = vec![];
                    for p in chunk {
                        let Ok(f) = resolve(r, p) else { continue };
                        let Ok(t) = fs::read_to_string(&f) else { continue };
                        // 读到一篇存一篇：哪怕别的文件卡在 iCloud 下载，已读到的下次启动也能秒开
                        let item = (p.clone(), mtime(&f), t);
                        crate::index::save_notes(&root, std::slice::from_ref(&item));
                        got.push(item);
                    }
                    got
                })
            })
            .collect();
        handles.into_iter().flat_map(|h| h.join().unwrap_or_default()).collect()
    });
    read.into_iter().map(|(p, _, t)| (p, t)).collect()
}

/// 加密笔记文件里的标记（和前端 `crypto.ts` 的信封格式一致）
const LOCKED_MARK: &str = "<!-- cloudnotebook:locked";

/// 每篇笔记上次由这个应用写入的内容的哈希，用来分辨「磁盘上的内容被别人改过」
static LAST_WRITTEN: std::sync::Mutex<std::collections::BTreeMap<String, u64>> = std::sync::Mutex::new(std::collections::BTreeMap::new());

fn hash(s: &str) -> u64 {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    s.hash(&mut h);
    h.finish()
}

pub fn write(r: &Path, path: &str, content: &str) -> Result<(), String> {
    let p = resolve(r, path)?;
    if let Some(parent) = p.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    if path.ends_with(".md") {
        let sealed = |s: &str| s.contains(LOCKED_MARK);
        if sealed(content) {
            // 加密后的笔记不留历史：加密前的明文快照会让加密形同虚设。之前留下的历史一并清掉
            crate::docs::history_purge(r, path);
        } else if let Ok(old) = fs::read_to_string(&p) {
            if old != content && !sealed(&old) {
                // 磁盘上的内容不是这个应用上次写的（同步、别的编辑器、AI 工具改过）：一定留一份，不受十分钟间隔限制。
                // 自己连续编辑时才按间隔节流
                let ours = LAST_WRITTEN.lock().unwrap_or_else(|e| e.into_inner()).get(path).is_some_and(|h| *h == hash(&old));
                let gap = if ours { crate::docs::SNAPSHOT_GAP_MS } else { 0 };
                let _ = crate::docs::snapshot(r, path, &old, gap);
            }
        }
        LAST_WRITTEN.lock().unwrap_or_else(|e| e.into_inner()).insert(path.to_string(), hash(content));
    }
    fs::write(&p, content).map_err(|e| e.to_string())?;
    if path.ends_with(".md") {
        crate::index::save_notes(&r.to_string_lossy(), &[(path.to_string(), mtime(&p), content.to_string())]);
    } else {
        crate::index::remember(&r.to_string_lossy(), path, &p, content.as_bytes());
    }
    Ok(())
}

pub fn mkdir(r: &Path, path: &str) -> Result<(), String> {
    fs::create_dir_all(resolve(r, path)?).map_err(|e| e.to_string())
}

pub fn rename(r: &Path, from: &str, to: &str) -> Result<(), String> {
    let dest = resolve(r, to)?;
    if dest.exists() {
        return Err("目标已存在".into());
    }
    fs::rename(resolve(r, from)?, dest).map_err(|e| e.to_string())?;
    carry_images(r, from, to);
    // 历史版本跟着走：不然改个名字，以前的版本就找不到了，还会被之后同名的新笔记继承
    crate::docs::history_moved(r, from, to);
    Ok(())
}

/// 笔记换了文件夹：把它引用的图片复制到新文件夹的 assets 里，否则 `assets/xxx.png` 这样的相对路径就找不到图了。
/// 用复制而不是移动，因为同一个文件夹里别的笔记可能引用同一张图。
fn carry_images(root: &Path, from: &str, to: &str) {
    let dir_of = |p: &str| p.rsplit_once('/').map_or(String::new(), |(d, _)| d.to_string());
    let (old_dir, new_dir) = (dir_of(from), dir_of(to));
    if !to.ends_with(".md") || old_dir == new_dir {
        return;
    }
    let Ok(md) = fs::read_to_string(root.join(to)) else { return };
    let Ok(images) = fs::read_dir(root.join(&old_dir).join("assets")) else { return };
    for e in images.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        let encoded = name.replace(' ', "%20");
        if !e.path().is_file() || !(md.contains(&format!("assets/{name}")) || md.contains(&format!("assets/{encoded}"))) {
            continue;
        }
        let dest = root.join(&new_dir).join("assets");
        if fs::create_dir_all(&dest).is_ok() && !dest.join(&name).exists() {
            let _ = fs::copy(e.path(), dest.join(&name));
        }
    }
}

/// 移到笔记库里的回收站：`.trash/<删除时间>/<文件名>`，
/// 原相对路径记在同目录的 `.origin` 里，用于恢复
pub fn move_to_trash(root: &Path, rel: &str) -> Result<(), String> {
    let stamp = std::time::SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let dir = root.join(".trash").join(stamp.to_string());
    fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let name = rel.rsplit('/').next().unwrap_or(rel);
    fs::rename(root.join(rel), dir.join(name)).map_err(|e| e.to_string())?;
    // 历史版本跟着进回收站：恢复时一起回来，永久删除时一起删掉，也不会被之后同名的新笔记继承
    crate::docs::history_to_trash(root, rel, &dir);
    fs::write(dir.join(".origin"), rel).map_err(|e| e.to_string())
}

pub fn trash(r: &Path, path: &str) -> Result<(), String> {
    resolve(r, path)?;
    move_to_trash(r, path)
}

#[derive(Serialize)]
pub struct TrashItem {
    /// 回收站内的相对路径，作为恢复/删除的标识
    id: String,
    /// 原来在笔记库里的位置
    path: String,
    /// 毫秒时间戳
    deleted_at: u64,
    is_dir: bool,
}

pub fn trash_list(r: &Path) -> Vec<TrashItem> {
    let mut out = vec![];
    let Ok(rd) = fs::read_dir(r.join(".trash")) else {
        return out;
    };
    for e in rd.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        let p = e.path();
        if p.is_dir() {
            let Ok(origin) = fs::read_to_string(p.join(".origin")) else {
                continue;
            };
            let base = origin.rsplit('/').next().unwrap_or(&origin).to_string();
            let item = p.join(&base);
            if !item.exists() {
                continue;
            }
            out.push(TrashItem {
                id: format!("{name}/{base}"),
                deleted_at: (name.parse::<u128>().unwrap_or(0) / 1_000_000) as u64,
                is_dir: item.is_dir(),
                path: origin,
            });
        } else if !name.starts_with('.') {
            // 早期版本的格式：`<秒>-<文件名>`，没有记录原目录，恢复到根目录
            let (stamp, orig) = name.split_once('-').unwrap_or(("0", &name));
            out.push(TrashItem {
                id: name.clone(),
                path: orig.to_string(),
                deleted_at: stamp.parse::<u64>().unwrap_or(0) * 1000,
                is_dir: false,
            });
        }
    }
    out.sort_by(|a, b| b.deleted_at.cmp(&a.deleted_at));
    out
}

fn trash_entry(r: &Path, id: &str) -> Result<PathBuf, String> {
    let p = resolve(r, &format!(".trash/{id}"))?;
    if !p.exists() {
        return Err("回收站里没有这一项".into());
    }
    Ok(p)
}

/// 放回原位置；原位置已被占用时加「(恢复)」后缀
pub fn restore(r: &Path, id: &str, path: &str) -> Result<String, String> {
    let src = trash_entry(r, id)?;
    resolve(r, path)?;
    let mut target = path.to_string();
    let mut n = 1;
    while r.join(&target).exists() {
        let (stem, ext) = match path.rsplit_once('.') {
            Some((s, e)) if !src.is_dir() => (s.to_string(), format!(".{e}")),
            _ => (path.to_string(), String::new()),
        };
        target = if n == 1 {
            format!("{stem} (恢复){ext}")
        } else {
            format!("{stem} (恢复 {n}){ext}")
        };
        n += 1;
    }
    let dest = r.join(&target);
    fs::create_dir_all(dest.parent().unwrap()).map_err(|e| e.to_string())?;
    fs::rename(&src, &dest).map_err(|e| e.to_string())?;
    if let Some(entry) = src.parent() {
        crate::docs::history_from_trash(r, entry, &target);
    }
    cleanup_empty(&r.join(".trash"));
    Ok(target)
}

pub fn delete_forever(r: &Path, id: &str) -> Result<(), String> {
    let p = trash_entry(r, id)?;
    if p.is_dir() {
        fs::remove_dir_all(&p)
    } else {
        fs::remove_file(&p)
    }
    .map_err(|e| e.to_string())?;
    if let Some(entry) = p.parent() {
        let _ = fs::remove_dir_all(entry.join(".history"));
    }
    cleanup_empty(&r.join(".trash"));
    Ok(())
}

pub fn empty_trash(r: &Path) -> Result<(), String> {
    let trash = r.join(".trash");
    if trash.exists() {
        fs::remove_dir_all(trash).map_err(|e| e.to_string())?;
    }
    Ok(())
}

/// 恢复或删除后，清掉只剩 `.origin` 的时间目录
fn cleanup_empty(trash: &Path) {
    let Ok(rd) = fs::read_dir(trash) else { return };
    for e in rd.flatten() {
        let p = e.path();
        let only_origin = p.is_dir()
            && fs::read_dir(&p)
                .map(|r| r.flatten().all(|k| k.file_name() == ".origin"))
                .unwrap_or(false);
        if only_origin {
            let _ = fs::remove_dir_all(&p);
        }
    }
}

fn asset_target(r: &Path, note: &str, ext: &str) -> Result<(PathBuf, String), String> {
    let ext = ext.to_ascii_lowercase();
    if !matches!(
        ext.as_str(),
        "png" | "jpg" | "jpeg" | "gif" | "webp" | "svg"
    ) {
        return Err("不支持的图片格式".into());
    }
    let note_dir = note.rsplit_once('/').map_or("", |(d, _)| d);
    let stamp = std::time::SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let name = format!("{stamp}.{ext}");
    let rel = if note_dir.is_empty() {
        format!("assets/{name}")
    } else {
        format!("{note_dir}/assets/{name}")
    };
    let p = resolve(r, &rel)?;
    fs::create_dir_all(p.parent().unwrap()).map_err(|e| e.to_string())?;
    Ok((p, format!("assets/{name}")))
}

/// 从访达拖入的图片：复制一份到笔记同级的 `assets/`，返回相对路径
pub fn import_image(r: &Path, note: &str, source: &Path) -> Result<String, String> {
    let src = source;
    let ext = src
        .extension()
        .and_then(|e| e.to_str())
        .ok_or("不支持的图片格式")?;
    let (dest, rel) = asset_target(r, note, ext)?;
    fs::copy(src, dest).map_err(|e| e.to_string())?;
    Ok(rel)
}

/// 保存粘贴的图片到笔记同级的 `assets/`，返回写进 Markdown 的相对路径
pub fn save_image(r: &Path, note: &str, ext: &str, bytes: &[u8]) -> Result<String, String> {
    let (p, rel) = asset_target(r, note, ext)?;
    fs::write(p, bytes).map_err(|e| e.to_string())?;
    Ok(rel)
}

pub fn percent_decode(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        // 按字节取后两位：按字符串切片的话，遇到多字节字符会切在字符中间而崩溃
        if b[i] == b'%' && i + 2 < b.len() {
            if let Some(v) = std::str::from_utf8(&b[i + 1..i + 3]).ok().and_then(|h| u8::from_str_radix(h, 16).ok()) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// 这个路径相比上次看到时，内容有没有变（看修改时间和大小；新出现、消失也算变）。
/// 文件系统事件里混着大量只改元数据的通知，用它筛掉。
pub fn really_changed(seen: &mut std::collections::HashMap<PathBuf, (std::time::SystemTime, u64)>, path: &Path) -> bool {
    match fs::symlink_metadata(path) {
        Ok(m) => {
            // 文件夹的修改时间只在里面增删条目时才变，同样适用
            let sig = (m.modified().unwrap_or(UNIX_EPOCH), m.len());
            seen.insert(path.to_path_buf(), sig) != Some(sig)
        }
        // 不在了：之前见过它才算一次变化
        Err(_) => seen.remove(path).is_some() || !seen.contains_key(path) && path.extension().is_some(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn history_follows_a_rename() {
        let _turn = crate::index::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("cn-rename-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("b")).unwrap();
        fs::write(root.join("a.md"), "第一版").unwrap();
        write(&root, "a.md", "第二版").unwrap();
        rename(&root, "a.md", "b/新名字.md").unwrap();
        let old = crate::docs::history_list(&root, "b/新名字.md").unwrap();
        assert_eq!(crate::docs::history_read(&root, "b/新名字.md", &old[0].id).unwrap(), "第一版");
        assert!(crate::docs::history_list(&root, "a.md").unwrap().is_empty());
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn copy_dir_resumes_without_overwriting() {
        let root = std::env::temp_dir().join(format!("cn-copy-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let (from, to) = (root.join("from"), root.join("to"));
        fs::create_dir_all(from.join("assets")).unwrap();
        fs::create_dir_all(&to).unwrap();
        fs::write(from.join("a.md"), "a").unwrap();
        fs::write(from.join("b.md"), "from old").unwrap();
        fs::write(from.join("assets/1.png"), [1u8, 2, 3]).unwrap();
        fs::write(from.join(".DS_Store"), "junk").unwrap();
        fs::write(from.join("assets/._1.png"), "junk").unwrap();
        // 新位置已经有一篇同名的（比如手机上写的）：不覆盖
        fs::write(to.join("b.md"), "already there").unwrap();
        assert_eq!(count_files(&from), 5);
        let mut seen = 0;
        copy_dir(&from, &to, &mut || seen += 1).unwrap();
        assert_eq!(seen, 5);
        assert!(!to.join(".DS_Store").exists() && !to.join("assets/._1.png").exists());
        assert_eq!(fs::read_to_string(to.join("a.md")).unwrap(), "a");
        assert_eq!(fs::read_to_string(to.join("b.md")).unwrap(), "already there");
        assert_eq!(fs::read(to.join("assets/1.png")).unwrap(), [1u8, 2, 3]);
        // 没有留下临时文件；再跑一遍也不出错
        assert!(!fs::read_dir(&to).unwrap().flatten().any(|e| e.file_name().to_string_lossy().ends_with(".cn-part")));
        copy_dir(&from, &to, &mut || {}).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn images_follow_a_note_to_another_folder() {
        let root = std::env::temp_dir().join(format!("cn-carry-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("a/assets")).unwrap();
        fs::create_dir_all(root.join("b")).unwrap();
        fs::write(root.join("a/assets/1.png"), "img1").unwrap();
        fs::write(root.join("a/assets/my pic.png"), "img2").unwrap();
        fs::write(root.join("a/assets/other.png"), "used elsewhere").unwrap();
        fs::write(root.join("b/n.md"), "![](assets/1.png) ![](assets/my%20pic.png)").unwrap();
        carry_images(&root, "a/n.md", "b/n.md");
        assert_eq!(fs::read_to_string(root.join("b/assets/1.png")).unwrap(), "img1");
        assert!(root.join("b/assets/my pic.png").exists());
        assert!(!root.join("b/assets/other.png").exists(), "only images the note uses");
        assert!(root.join("a/assets/1.png").exists(), "originals stay for other notes");
    }

    #[test]
    fn metadata_only_events_are_not_changes() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("cn-watch-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let f = dir.join("a.md");
        fs::write(&f, "one").unwrap();
        let mut seen = std::collections::HashMap::new();
        assert!(really_changed(&mut seen, &f), "first sighting counts");
        assert!(!really_changed(&mut seen, &f), "same content again does not");
        // 只改权限：ctime 变了，内容和修改时间没变
        fs::set_permissions(&f, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(!really_changed(&mut seen, &f));
        fs::write(&f, "three!").unwrap();
        assert!(really_changed(&mut seen, &f), "new content");
        fs::remove_file(&f).unwrap();
        assert!(really_changed(&mut seen, &f), "deleted");
        assert!(really_changed(&mut seen, &dir.join("never-seen.md")), "a deletion we had not tracked still counts for notes");
    }

    #[test]
    fn percent_decoding_never_panics() {
        assert_eq!(percent_decode("a%20b"), "a b");
        assert_eq!(percent_decode("%E4%B8%AD"), "中");
        assert_eq!(percent_decode("%中文%"), "%中文%");
        assert_eq!(percent_decode("100%"), "100%");
    }

    #[test]
    fn trash_keeps_origin_for_restore() {
        let root = std::env::temp_dir().join(format!("cn-trash-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("工作/项目A")).unwrap();
        fs::write(root.join("工作/项目A/n.md"), "x").unwrap();
        move_to_trash(&root, "工作/项目A/n.md").unwrap();
        assert!(!root.join("工作/项目A/n.md").exists());
        let dir = fs::read_dir(root.join(".trash"))
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path();
        assert_eq!(
            fs::read_to_string(dir.join(".origin")).unwrap(),
            "工作/项目A/n.md"
        );
        assert!(dir.join("n.md").exists());
        // 整个文件夹删除
        move_to_trash(&root, "工作/项目A").unwrap();
        assert!(!root.join("工作/项目A").exists());
        cleanup_empty(&root.join(".trash"));
        assert_eq!(fs::read_dir(root.join(".trash")).unwrap().count(), 2);
    }
}

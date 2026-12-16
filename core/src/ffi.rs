//! 给 Swift 用的入口。只有一个通用函数：方法名 + JSON 参数 → JSON 结果。
//!
//! 结果总是 `{"ok": …}` 或 `{"err": "…"}`。返回的字符串由这边分配，用完要调 `cn_free` 还回来。
//! 图片这种大块字节单独走 `cn_save_image`，不塞进 JSON。
//! 所有函数都会读写磁盘（iCloud 上的文件还可能要等下载），不要在主线程上调。

use crate::{docs, icloud, index, library, mcp, safe, sealed, tasks};
use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char, c_int};
use std::path::{Path, PathBuf};
use std::sync::RwLock;

static ROOT: RwLock<Option<PathBuf>> = RwLock::new(None);
/// 应用自己的数据目录：索引库、项目绑定
static DATA: RwLock<Option<PathBuf>> = RwLock::new(None);
/// 数据目录里记着笔记库在哪的文件：MCP 服务单独启动时没有界面，靠它找到笔记库
const WHERE: &str = "library.json";

fn data() -> Result<PathBuf, String> {
    DATA.read().unwrap_or_else(|e| e.into_inner()).clone().ok_or_else(|| "笔记库还没打开".into())
}

fn root() -> Result<PathBuf, String> {
    ROOT.read().unwrap_or_else(|e| e.into_inner()).clone().ok_or_else(|| "笔记库还没打开".into())
}

fn text<'a>(args: &'a Value, key: &str) -> Result<&'a str, String> {
    args[key].as_str().ok_or_else(|| format!("缺少参数 {key}"))
}

fn to<T: serde::Serialize>(v: T) -> Result<Value, String> {
    serde_json::to_value(v).map_err(|e| e.to_string())
}

fn dispatch(method: &str, a: &Value) -> Result<Value, String> {
    if method == "open" {
        // root：笔记库；data：应用自己的数据目录，放索引库
        let r = PathBuf::from(text(a, "root")?);
        std::fs::create_dir_all(&r).map_err(|e| e.to_string())?;
        let d = PathBuf::from(text(a, "data")?);
        index::init(&d);
        std::fs::create_dir_all(&d).map_err(|e| e.to_string())?;
        let here = json!({ "root": r }).to_string();
        if std::fs::read_to_string(d.join(WHERE)).ok().as_deref() != Some(&here) {
            std::fs::write(d.join(WHERE), here).map_err(|e| e.to_string())?;
        }
        *DATA.write().unwrap_or_else(|e| e.into_inner()) = Some(d);
        *ROOT.write().unwrap_or_else(|e| e.into_inner()) = Some(r);
        return Ok(Value::Null);
    }
    let r = root()?;
    match method {
        "snapshot" => to(index::snapshot(&r.to_string_lossy())),
        "tree" => to(library::tree(&r)),
        "read" => to(library::read(&r, text(a, "path")?)?),
        "read_many" => {
            let paths: Vec<String> = serde_json::from_value(a["paths"].clone()).map_err(|e| e.to_string())?;
            to(library::read_many(&r, &paths))
        }
        "write" => to(library::write(&r, text(a, "path")?, text(a, "content")?)?),
        "mkdir" => to(library::mkdir(&r, text(a, "path")?)?),
        "rename" => {
            let (from, new) = (text(a, "from")?, text(a, "to")?);
            let done = library::rename(&r, from, new)?;
            // 绑定了项目的文件夹改了名，绑定跟着改
            docs::folder_moved(&data()?, from, new);
            to(done)
        }
        "trash" => to(library::trash(&r, text(a, "path")?)?),
        "trash_list" => to(library::trash_list(&r)),
        "restore" => to(library::restore(&r, text(a, "id")?, text(a, "path")?)?),
        "delete_forever" => to(library::delete_forever(&r, text(a, "id")?)?),
        "empty_trash" => to(library::empty_trash(&r)?),
        // 把还只在 iCloud 上的文件叫下来（只是发起，不等下载完）
        "download" => to(icloud::download_tree(&r)),
        "find" => to(index::find(text(a, "query")?)?),
        "history_list" => to(docs::history_list(&r, text(a, "path")?)?),
        "history_read" => to(docs::history_read(&r, text(a, "path")?, text(a, "id")?)?),
        "history_restore" => {
            let path = text(a, "path")?;
            let content = docs::history_restore(&r, path, text(a, "id")?)?;
            index::save_notes(&r.to_string_lossy(), &[(path.to_string(), library::mtime(&r.join(path)), content.clone())]);
            to(content)
        }
        // 立刻留一份历史，不管离上一份多久
        "snapshot_now" => to(docs::snapshot(&r, text(a, "path")?, text(a, "content")?, 0)?),
        "docs_info" => {
            let c = docs::load_config(&data()?);
            Ok(json!({ "write": c.write, "broken": c.broken, "projects": c.projects }))
        }
        "docs_bind" => {
            let dir = Path::new(text(a, "dir")?);
            if !dir.is_dir() {
                return Err("目录不存在".into());
            }
            to(docs::bind(&data()?, &r, text(a, "folder")?, dir)?)
        }
        "docs_unbind" => to(docs::unbind(&data()?, text(a, "folder")?)?),
        "docs_set_write" => {
            let mut c = docs::load_config(&data()?);
            c.write = a["allow"].as_bool().ok_or("Missing argument: allow")?;
            to(docs::save_config(&data()?, &c)?)
        }
        // 只算出改了状态之后的全文，由界面去存。status 为空表示不再当项目文档
        "docs_mark" => {
            let status = a["status"].as_str().map(String::from);
            if status.as_deref().is_some_and(|s| !docs::STATUSES.contains(&s)) {
                return Err("Unknown status".into());
            }
            let mut pairs = vec![("status", status.clone())];
            if status.as_deref() != Some("superseded") {
                pairs.push(("superseded_by", None));
            }
            to(docs::set(text(a, "content")?, &pairs))
        }
        "task_read" => to(tasks::read(&r, text(a, "path")?)?),
        "task_new" => {
            let new = tasks::New { title: text(a, "title")?, brief: text(a, "brief")?, assignee: a["assignee"].as_str().unwrap_or("") };
            let d = tasks::create(&data()?, &r, text(a, "folder")?, tasks::ME, &new)?;
            noted(&r, &d.task.path);
            to(d.task.path)
        }
        // 用户说的话、做的决定
        "task_say" | "task_decide" => {
            let path = text(a, "path")?;
            let said = a["text"].as_str().unwrap_or("");
            let act = if method == "task_say" { tasks::Act::Reply(said) } else { tasks::Act::Decide { state: text(a, "state")?, assignee: a["assignee"].as_str(), text: said } };
            let d = tasks::act(&data()?, &r, path, tasks::ME, &act, &[])?;
            noted(&r, path);
            to(d)
        }
        // 两台设备各写了一份：把另一份并进来。合不了给 false
        "task_merge" => {
            let path = text(a, "path")?;
            let done = tasks::merge_in(&data()?, &r, path, text(a, "other")?)?;
            noted(&r, path);
            to(done)
        }
        "lock_status" => to(sealed::status(&r)?),
        "lock_setup" => to(sealed::setup(&r, text(a, "password")?, a["hint"].as_str().map(String::from))?),
        "lock_unlock" => to(sealed::unlock(&r, text(a, "password")?)?),
        "lock_lock" => to(sealed::lock()),
        "seal" => to(sealed::seal(text(a, "markdown")?)?),
        "unseal" => to(sealed::unseal(text(a, "envelope")?)?),
        "safe_status" => to(safe::status(&r)?),
        "safe_setup" => to(safe::setup(&r, text(a, "password")?, a["hint"].as_str().unwrap_or_default())?),
        "safe_unlock" => to(safe::unlock(&r, text(a, "password")?)?),
        "safe_recover" => to(safe::recover(&r, text(a, "recovery")?, text(a, "password")?, a["hint"].as_str().unwrap_or_default())?),
        "safe_change_password" => to(safe::change_password(&r, text(a, "old")?, text(a, "password")?, a["hint"].as_str().unwrap_or_default())?),
        "safe_new_recovery" => to(safe::new_recovery(&r)?),
        "safe_lock" => to(safe::lock()),
        "safe_export_key" => to(safe::export_key()?.as_str()),
        "safe_unlock_with_key" => to(safe::unlock_with_key(&r, text(a, "key")?)?),
        "safe_list" => to(safe::list(&r)?),
        "safe_save" => to(safe::save(&r, a["item"].clone())?),
        "safe_delete" => {
            let files: Vec<String> = serde_json::from_value(a["files"].clone()).unwrap_or_default();
            to(safe::delete(&r, text(a, "id")?, &files)?)
        }
        "safe_remove_file" => to(safe::remove_file(&r, text(a, "id")?)?),
        _ => Err(format!("没有这个方法：{method}")),
    }
}

/// 文件不是经 `library::write` 写的：把索引补上，搜索才找得到
fn noted(r: &Path, rel: &str) {
    let p = r.join(rel);
    if let Ok(s) = std::fs::read_to_string(&p) {
        index::save_notes(&r.to_string_lossy(), &[(rel.to_string(), library::mtime(&p), s)]);
    }
}

/// 出错和崩溃都变成 `err`：panic 不能越过 C 的边界
fn answer(f: impl FnOnce() -> Result<Value, String> + std::panic::UnwindSafe) -> *mut c_char {
    let v = match std::panic::catch_unwind(f) {
        Ok(Ok(v)) => json!({ "ok": v }),
        Ok(Err(e)) => json!({ "err": e }),
        Err(_) => json!({ "err": "内部错误" }),
    };
    // JSON 里的 NUL 会写成 \u0000，所以这里不会失败
    CString::new(v.to_string()).unwrap_or_default().into_raw()
}

/// # Safety
/// `p` 必须是有效的、以 NUL 结尾的字符串
unsafe fn string(p: *const c_char) -> Result<String, String> {
    if p.is_null() {
        return Err("空指针".into());
    }
    unsafe { CStr::from_ptr(p) }.to_str().map(String::from).map_err(|e| e.to_string())
}

/// # Safety
/// 两个参数都必须是有效的、以 NUL 结尾的 UTF-8 字符串。返回值用 `cn_free` 释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_call(method: *const c_char, args: *const c_char) -> *mut c_char {
    let (method, args) = unsafe { (string(method), string(args)) };
    answer(move || {
        let args: Value = serde_json::from_str(&args?).map_err(|e| e.to_string())?;
        dispatch(&method?, &args)
    })
}

/// 命令行用法（`<可执行文件> mcp`）：参数是 JSON 字符串数组。返回 1 表示已经处理完，不用再开界面。
/// 会一直占着标准输入输出，直到对方断开。
/// # Safety
/// 三个参数都必须是有效的、以 NUL 结尾的 UTF-8 字符串。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_cli(args: *const c_char, data: *const c_char, version: *const c_char) -> c_int {
    let (args, data, version) = unsafe { (string(args), string(data), string(version)) };
    let done = std::panic::catch_unwind(move || {
        let args: Vec<String> = args.ok().and_then(|a| serde_json::from_str(&a).ok()).unwrap_or_default();
        mcp::cli(&args, || {
            let d = PathBuf::from(data?);
            mcp::Ctx::new(d.clone(), saved_root(&d)?, &version?)
        })
    });
    // 崩了也不能接着去开界面
    c_int::from(done.unwrap_or(true))
}

fn saved_root(data: &Path) -> Result<PathBuf, String> {
    std::fs::read_to_string(data.join(WHERE))
        .ok()
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| v["root"].as_str().map(PathBuf::from))
        .ok_or_else(|| "Open Cloud Notebook once first, so it can record where your library is.".into())
}

/// 把图片存到笔记旁边的 `assets/`，返回写进 Markdown 的相对路径。
/// # Safety
/// `note`、`ext` 是有效的 C 字符串，`bytes` 指向至少 `len` 个字节。返回值用 `cn_free` 释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_save_image(note: *const c_char, ext: *const c_char, bytes: *const u8, len: usize) -> *mut c_char {
    let (note, ext) = unsafe { (string(note), string(ext)) };
    let data: &[u8] = if bytes.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(bytes, len) } };
    answer(move || to(library::save_image(&root()?, &note?, &ext?, data)?))
}

/// 加密保存证件夹的附件，返回附件 id
/// # Safety
/// `bytes` 指向至少 `len` 个字节。返回值用 `cn_free` 释放。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_safe_attach(bytes: *const u8, len: usize) -> *mut c_char {
    let data: &[u8] = if bytes.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(bytes, len) } };
    answer(move || to(safe::attach(&root()?, data)?))
}

/// 解密证件夹的附件。成功时返回字节、长度写进 `len`，用 `cn_free_bytes` 释放；失败返回空指针
/// # Safety
/// `id` 是有效的 C 字符串，`len` 可写。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_safe_file(id: *const c_char, len: *mut usize) -> *mut u8 {
    let id = unsafe { string(id) };
    let got = std::panic::catch_unwind(move || safe::read_file(&root()?, &id?)).unwrap_or_else(|_| Err(String::new()));
    let Ok(data) = got else { return std::ptr::null_mut() };
    let boxed: Box<[u8]> = data.as_slice().into();
    unsafe { *len = boxed.len() };
    Box::into_raw(boxed) as *mut u8
}

/// 先把内容清零再释放：里面是解密后的证件照、合同
/// # Safety
/// `p`、`len` 必须是 `cn_safe_file` 给出的那一对，且只能还一次
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_free_bytes(p: *mut u8, len: usize) {
    if !p.is_null() {
        use zeroize::Zeroize;
        let mut b = unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(p, len)) };
        b.zeroize();
    }
}

/// # Safety
/// `p` 必须是上面返回字符串的函数返回的指针，且只能还一次
#[unsafe(no_mangle)]
pub unsafe extern "C" fn cn_free(p: *mut c_char) {
    if !p.is_null() {
        drop(unsafe { CString::from_raw(p) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(method: &str, args: Value) -> Value {
        let (m, a) = (CString::new(method).unwrap(), CString::new(args.to_string()).unwrap());
        unsafe {
            let p = cn_call(m.as_ptr(), a.as_ptr());
            let v = serde_json::from_str(CStr::from_ptr(p).to_str().unwrap()).unwrap();
            cn_free(p);
            v
        }
    }

    #[test]
    fn library_through_the_c_boundary() {
        let _turn = index::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let base = std::env::temp_dir().join(format!("cn-ffi-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let root = base.join("库");
        assert_eq!(call("open", json!({ "root": root, "data": base.join("data") }))["ok"], Value::Null);
        assert!(call("write", json!({ "path": "工作/周会.md", "content": "# 周会\n\n讨论下载速度" }))["err"].is_null());
        assert_eq!(call("tree", json!({}))["ok"][0]["children"][0]["path"], "工作/周会.md");
        assert_eq!(call("find", json!({ "query": "下载速度" }))["ok"][0]["path"], "工作/周会.md");
        // 路径不能跑到笔记库外面
        assert!(call("write", json!({ "path": "../x.md", "content": "" }))["err"].is_string());
        assert!(call("read", json!({ "path": "/etc/passwd" }))["err"].is_string());
        call("trash", json!({ "path": "工作/周会.md" }));
        let item = call("trash_list", json!({}))["ok"][0].clone();
        assert_eq!(call("restore", json!({ "id": item["id"], "path": item["path"] }))["ok"], "工作/周会.md");
        // 项目文档：绑定跟着文件夹改名，MCP 服务能找到同一个笔记库
        assert_eq!(saved_root(&base.join("data")).unwrap(), root);
        assert!(saved_root(&base).is_err());
        let repo = base.join("repo");
        std::fs::create_dir_all(repo.join(".git")).unwrap();
        assert!(call("docs_bind", json!({ "folder": "工作", "dir": base.join("没有") }))["err"].is_string());
        assert!(call("docs_bind", json!({ "folder": "工作", "dir": root }))["err"].is_string());
        assert_eq!(call("docs_bind", json!({ "folder": "工作", "dir": repo }))["ok"]["folder"], "工作");
        call("rename", json!({ "from": "工作", "to": "项目" }));
        assert_eq!(call("docs_info", json!({}))["ok"]["projects"][0]["folder"], "项目");
        call("rename", json!({ "from": "项目", "to": "工作" }));
        call("docs_set_write", json!({ "allow": false }));
        assert_eq!(call("docs_info", json!({}))["ok"]["write"], false);
        call("docs_unbind", json!({ "folder": "工作" }));
        assert_eq!(call("docs_info", json!({}))["ok"]["projects"], json!([]));
        let marked = call("docs_mark", json!({ "content": "# 甲\n", "status": "superseded" }))["ok"].as_str().unwrap().to_string();
        assert!(marked.contains("status: superseded") && marked.ends_with("# 甲\n"), "{marked}");
        assert_eq!(call("docs_mark", json!({ "content": marked }))["ok"], "# 甲\n");
        assert!(call("docs_mark", json!({ "content": "", "status": "x" }))["err"].is_string());
        assert!(call("nope", json!({}))["err"].is_string());
        assert!(call("write", json!({}))["err"].is_string());
        let (n, e) = (CString::new("工作/周会.md").unwrap(), CString::new("png").unwrap());
        let rel: Value = unsafe {
            let p = cn_save_image(n.as_ptr(), e.as_ptr(), [1u8, 2].as_ptr(), 2);
            let v = serde_json::from_str(CStr::from_ptr(p).to_str().unwrap()).unwrap();
            cn_free(p);
            v
        };
        assert_eq!(std::fs::read(root.join("工作").join(rel["ok"].as_str().unwrap())).unwrap(), [1, 2]);
        let _ = std::fs::remove_dir_all(&base);
    }
}

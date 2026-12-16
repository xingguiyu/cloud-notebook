//! 证件夹在桌面外壳（Tauri）里的入口：把界面的调用转给共用核心 `cn_core::safe`，
//! 加上桌面版自己的指纹解锁（数据密钥存在钥匙串里，先过一次系统的生物识别）。

use cn_core::safe::{self, Status};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs;
use std::path::PathBuf;
use tauri::{AppHandle, Manager};
use zeroize::Zeroizing;

const TOUCHID_SECRET: &str = "safe-touchid-dek";

/// 密钥派生很耗 CPU，读附件可能要等 iCloud 下载：都放到阻塞线程里跑
async fn blocking<T: Send + 'static>(f: impl FnOnce() -> Result<T, String> + Send + 'static) -> Result<T, String> {
    tauri::async_runtime::spawn_blocking(f).await.map_err(|e| e.to_string())?
}

fn root(app: &AppHandle) -> Result<PathBuf, String> {
    crate::vault::root(app)
}

// ---------------- 本机设置（不同步） ----------------

#[derive(Serialize, Deserialize, Default)]
struct Local {
    touchid: bool,
}

fn local_path(app: &AppHandle) -> Option<PathBuf> {
    app.path().app_config_dir().ok().map(|d| d.join("safe-local.json"))
}

fn load_local(app: &AppHandle) -> Local {
    local_path(app).and_then(|p| fs::read(p).ok()).and_then(|b| serde_json::from_slice(&b).ok()).unwrap_or_default()
}

fn save_local(app: &AppHandle, l: &Local) {
    if let Some(p) = local_path(app) {
        if let Some(d) = p.parent() {
            let _ = fs::create_dir_all(d);
        }
        let _ = fs::write(p, serde_json::to_vec(l).unwrap_or_default());
    }
}

#[derive(Serialize)]
pub struct SafeStatus {
    #[serde(flatten)]
    core: Status,
    biometric_available: bool,
    biometric_enabled: bool,
}

#[tauri::command]
pub async fn safe_status(app: AppHandle) -> Result<SafeStatus, String> {
    Ok(SafeStatus {
        core: safe::status(&root(&app)?)?,
        biometric_available: biometric::available(),
        biometric_enabled: load_local(&app).touchid,
    })
}

#[tauri::command]
pub async fn safe_setup(app: AppHandle, password: String, hint: String) -> Result<String, String> {
    blocking(move || safe::setup(&root(&app)?, &password, &hint)).await
}

#[tauri::command]
pub async fn safe_unlock(app: AppHandle, password: String) -> Result<(), String> {
    blocking(move || safe::unlock(&root(&app)?, &password)).await
}

#[tauri::command]
pub async fn safe_recover(app: AppHandle, recovery: String, password: String, hint: String) -> Result<(), String> {
    blocking(move || safe::recover(&root(&app)?, &recovery, &password, &hint)).await
}

#[tauri::command]
pub async fn safe_change_password(app: AppHandle, old: String, password: String, hint: String) -> Result<(), String> {
    blocking(move || safe::change_password(&root(&app)?, &old, &password, &hint)).await
}

#[tauri::command]
pub async fn safe_new_recovery(app: AppHandle) -> Result<String, String> {
    safe::new_recovery(&root(&app)?)
}

#[tauri::command]
pub async fn safe_lock() {
    safe::lock();
}

/// 开关 Touch ID 解锁（开启需要已解锁，并先通过一次生物识别确认是本人）
#[tauri::command]
pub async fn safe_set_biometric(app: AppHandle, enabled: bool) -> Result<(), String> {
    if enabled {
        let key = safe::export_key()?;
        blocking(|| biometric::authenticate("开启证件夹的快速解锁")).await?;
        crate::secrets::set_raw(TOUCHID_SECRET, &key)?;
    } else {
        crate::secrets::delete_raw(TOUCHID_SECRET);
    }
    save_local(&app, &Local { touchid: enabled });
    Ok(())
}

#[tauri::command]
pub async fn safe_unlock_biometric(app: AppHandle) -> Result<(), String> {
    if !load_local(&app).touchid {
        return Err("没有开启快速解锁".into());
    }
    blocking(|| biometric::authenticate("解锁证件夹")).await?;
    let key = Zeroizing::new(crate::secrets::get(TOUCHID_SECRET)?.ok_or("快速解锁的密钥不见了，请用主密码解锁")?);
    blocking(move || safe::unlock_with_key(&root(&app)?, &key)).await
}

#[tauri::command]
pub async fn safe_list(app: AppHandle) -> Result<Vec<Value>, String> {
    blocking(move || safe::list(&root(&app)?)).await
}

#[tauri::command]
pub async fn safe_save(app: AppHandle, item: Value) -> Result<Value, String> {
    safe::save(&root(&app)?, item)
}

#[tauri::command]
pub async fn safe_delete(app: AppHandle, id: String, files: Vec<String>) -> Result<(), String> {
    safe::delete(&root(&app)?, &id, &files)
}

/// 加密保存附件，原始字节走请求体；返回附件 id
#[tauri::command]
pub async fn safe_attach(app: AppHandle, request: tauri::ipc::Request<'_>) -> Result<String, String> {
    let tauri::ipc::InvokeBody::Raw(bytes) = request.body() else {
        return Err("需要原始文件数据".into());
    };
    safe::attach(&root(&app)?, bytes)
}

/// 解密附件，原始字节返回给前端显示
#[tauri::command]
pub async fn safe_file(app: AppHandle, id: String) -> Result<tauri::ipc::Response, String> {
    blocking(move || Ok(tauri::ipc::Response::new(safe::read_file(&root(&app)?, &id)?.to_vec()))).await
}

/// 把附件解密另存到用户选的位置
#[tauri::command]
pub async fn safe_export_file(app: AppHandle, id: String, dest: String) -> Result<(), String> {
    blocking(move || fs::write(dest, safe::read_file(&root(&app)?, &id)?.as_slice()).map_err(|e| e.to_string())).await
}

/// 从访达拖进证件夹的文件：系统拖放只给路径，这里读出内容（只在解锁时、只读普通文件）
#[tauri::command]
pub async fn safe_read_dropped(path: String) -> Result<tauri::ipc::Response, String> {
    if !safe::is_unlocked() {
        return Err("证件夹已锁定".into());
    }
    let p = PathBuf::from(&path);
    let meta = fs::metadata(&p).map_err(|e| e.to_string())?;
    if !meta.is_file() || meta.len() > 100 << 20 {
        return Err("文件不存在或超过 100 MB".into());
    }
    Ok(tauri::ipc::Response::new(fs::read(&p).map_err(|e| e.to_string())?))
}

#[tauri::command]
pub async fn safe_remove_file(app: AppHandle, id: String) -> Result<(), String> {
    safe::remove_file(&root(&app)?, &id)
}

// ---------------- Touch ID / Face ID ----------------

#[cfg(any(target_os = "macos", target_os = "ios"))]
mod biometric {
    use block2::RcBlock;
    use objc2::runtime::Bool;
    use objc2_foundation::{NSError, NSString};
    use objc2_local_authentication::{LAContext, LAPolicy};

    pub fn available() -> bool {
        unsafe {
            let ctx = LAContext::new();
            ctx.canEvaluatePolicy_error(LAPolicy::DeviceOwnerAuthenticationWithBiometrics)
                .is_ok()
        }
    }

    /// 弹出系统的 Touch ID / Face ID 验证，阻塞等结果（在阻塞线程里调用）
    pub fn authenticate(reason: &str) -> Result<(), String> {
        let (tx, rx) = std::sync::mpsc::channel::<Result<(), String>>();
        let block = RcBlock::new(move |ok: Bool, err: *mut NSError| {
            let r = if ok.as_bool() {
                Ok(())
            } else if err.is_null() {
                Err("验证失败".to_string())
            } else {
                Err(unsafe { (*err).localizedDescription() }.to_string())
            };
            let _ = tx.send(r);
        });
        unsafe {
            let ctx = LAContext::new();
            ctx.evaluatePolicy_localizedReason_reply(
                LAPolicy::DeviceOwnerAuthenticationWithBiometrics,
                &NSString::from_str(reason),
                &block,
            );
        }
        rx.recv_timeout(std::time::Duration::from_secs(120))
            .map_err(|_| "验证超时".to_string())?
    }
}

#[cfg(not(any(target_os = "macos", target_os = "ios")))]
mod biometric {
    pub fn available() -> bool {
        false
    }
    pub fn authenticate(_: &str) -> Result<(), String> {
        Err("这台设备不支持生物识别".into())
    }
}

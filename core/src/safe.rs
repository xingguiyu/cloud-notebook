//! 证件夹 / 密码库：证件、银行卡、网站密码、密钥、公司证照合同等。
//!
//! 安全设计：
//! - 独立的主密码（和加密笔记分开），Argon2id（64 MiB, 3 轮）派生密钥加密数据密钥（DEK）；
//!   另有一份恢复密钥也能解开 DEK，忘记密码时用它重设。
//! - 每个条目单独一个 AES-256-GCM 加密文件（条目 id 作为附加认证数据，防止文件被调换）；
//!   附件（证件照片、合同 PDF）同样加密。云端和同步盘只看到密文。
//! - DEK 只在 Rust 内存里，锁定时清零；前端只在解锁期间拿到解密后的条目。
//! - 不进全文索引、不进 RAG，也不会发给 AI。
//! - Touch ID / Face ID：开启后 DEK 存进系统钥匙串，取出前必须通过生物识别。
//!
//! 存储：笔记库 `.cloudnotebook/safe/`（随 Google Drive 同步）
//! - keys.json        包装后的 DEK、KDF 参数、密码提示
//! - items/<id>.json  每个条目一个文件；删除留墓碑，两台设备改不同条目互不冲突
//! - files/<id>.enc   加密附件

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use zeroize::{Zeroize, Zeroizing};

type Key = Zeroizing<[u8; 32]>;

static DEK: Mutex<Option<Key>> = Mutex::new(None);

const ARGON_M: u32 = 64 * 1024;
const ARGON_T: u32 = 3;
const ARGON_P: u32 = 1;
const FILE_MAGIC: &[u8; 4] = b"CNS1";

fn dir(root: &Path) -> PathBuf {
    root.join(".cloudnotebook/safe")
}

/// 证件夹文件都走本地副本读写（iCloud 只留在云端的文件不用每次下载）
fn cached_read(root: &Path, abs: &Path) -> std::io::Result<Vec<u8>> {
    let rel = abs.strip_prefix(root).unwrap_or(abs).to_string_lossy().replace('\\', "/");
    crate::index::read_cached(&root.to_string_lossy(), &rel, abs)
}

/// 先写临时文件再改名：写到一半断电、应用被系统杀掉，也不会留下半个文件盖掉原来的
fn cached_write(root: &Path, abs: &Path, data: &[u8]) -> Result<(), String> {
    let name = abs.file_name().unwrap_or_default().to_string_lossy();
    let tmp = abs.with_file_name(format!(".{name}.tmp"));
    fs::write(&tmp, data).and_then(|()| fs::rename(&tmp, abs)).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        e.to_string()
    })?;
    let rel = abs.strip_prefix(root).unwrap_or(abs).to_string_lossy().replace('\\', "/");
    crate::index::remember(&root.to_string_lossy(), &rel, abs, data);
    Ok(())
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn random<const N: usize>() -> [u8; N] {
    let mut b = [0u8; N];
    rand::thread_rng().fill_bytes(&mut b);
    b
}

// ---------------- 加解密 ----------------

fn encrypt(key: &[u8; 32], aad: &[u8], plain: &[u8]) -> Result<([u8; 12], Vec<u8>), String> {
    let iv = random::<12>();
    let ct = Aes256Gcm::new_from_slice(key)
        .map_err(|e| e.to_string())?
        .encrypt(Nonce::from_slice(&iv), Payload { msg: plain, aad })
        .map_err(|_| "加密失败".to_string())?;
    Ok((iv, ct))
}

fn decrypt(key: &[u8; 32], aad: &[u8], iv: &[u8], ct: &[u8]) -> Result<Zeroizing<Vec<u8>>, ()> {
    if iv.len() != 12 {
        return Err(());
    }
    Aes256Gcm::new_from_slice(key)
        .map_err(|_| ())?
        .decrypt(Nonce::from_slice(iv), Payload { msg: ct, aad })
        .map(Zeroizing::new)
        .map_err(|_| ())
}

fn argon(password: &str, salt: &[u8], m: u32, t: u32, p: u32) -> Result<Key, String> {
    use argon2::{Algorithm, Argon2, Params, Version};
    if m < 19 * 1024 || t < 2 {
        return Err("密钥派生参数过低".into());
    }
    let params = Params::new(m, t, p, Some(32)).map_err(|e| e.to_string())?;
    let mut out = Zeroizing::new([0u8; 32]);
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(password.as_bytes(), salt, out.as_mut())
        .map_err(|e| e.to_string())?;
    Ok(out)
}

/// 恢复密钥：160 位随机数，显示成 8 组 Crockford Base32（去掉易混的 I L O U）
const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

fn format_recovery(bytes: &[u8; 20]) -> String {
    let mut bits = 0u32;
    let mut n = 0;
    let mut chars = String::new();
    for &b in bytes {
        bits = (bits << 8) | b as u32;
        n += 8;
        while n >= 5 {
            n -= 5;
            chars.push(ALPHABET[((bits >> n) & 31) as usize] as char);
        }
    }
    chars
        .as_bytes()
        .chunks(4)
        .map(|c| std::str::from_utf8(c).unwrap())
        .collect::<Vec<_>>()
        .join("-")
}

fn parse_recovery(text: &str) -> Option<[u8; 20]> {
    let clean: Vec<u8> = text
        .to_ascii_uppercase()
        .bytes()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| match c {
            b'O' => b'0',
            b'I' | b'L' => b'1',
            c => c,
        })
        .collect();
    if clean.len() != 32 {
        return None;
    }
    let mut out = [0u8; 20];
    let (mut bits, mut n, mut i) = (0u32, 0, 0);
    for c in clean {
        let v = ALPHABET.iter().position(|&a| a == c)? as u32;
        bits = (bits << 5) | v;
        n += 5;
        if n >= 8 {
            n -= 8;
            out[i] = (bits >> n) as u8;
            i += 1;
        }
    }
    Some(out)
}

fn recovery_kek(rk: &[u8; 20]) -> Key {
    let mut h = Sha256::new();
    h.update(b"cloudnotebook-safe-recovery-v1");
    h.update(rk);
    Zeroizing::new(h.finalize().into())
}

// ---------------- keys.json ----------------

#[derive(Serialize, Deserialize, Clone)]
struct Wrapped {
    iv: String,
    data: String,
}

#[derive(Serialize, Deserialize, Clone)]
struct Kdf {
    alg: String,
    salt: String,
    m: u32,
    t: u32,
    p: u32,
}

#[derive(Serialize, Deserialize, Clone)]
struct Keys {
    version: u32,
    kdf: Kdf,
    by_password: Wrapped,
    by_recovery: Wrapped,
    #[serde(default)]
    hint: String,
}

const DEK_AAD: &[u8] = b"cloudnotebook-safe-dek-v1";

fn wrap(kek: &[u8; 32], dek: &[u8; 32]) -> Result<Wrapped, String> {
    let (iv, ct) = encrypt(kek, DEK_AAD, dek)?;
    Ok(Wrapped {
        iv: B64.encode(iv),
        data: B64.encode(ct),
    })
}

fn unwrap(kek: &[u8; 32], w: &Wrapped) -> Option<Key> {
    let iv = B64.decode(&w.iv).ok()?;
    let ct = B64.decode(&w.data).ok()?;
    let plain = decrypt(kek, DEK_AAD, &iv, &ct).ok()?;
    let mut k = Zeroizing::new([0u8; 32]);
    if plain.len() != 32 {
        return None;
    }
    k.copy_from_slice(&plain);
    Some(k)
}

/// 没有设置过返回 None。「有但现在读不到」一定要报错，不能当成没设置过：
/// 那样界面会让人重新设一个密码，新密钥盖掉旧的，原来的证件就永远解不开了。
fn load_keys(root: &Path) -> Result<Option<Keys>, String> {
    let file = dir(root).join("keys.json");
    match cached_read(root, &file) {
        Ok(t) => serde_json::from_slice(&t).map(Some).map_err(|_| "证件夹密钥文件损坏".into()),
        Err(_) => {
            let has_items = fs::read_dir(dir(root).join("items")).is_ok_and(|mut d| d.next().is_some());
            if file.exists() || dir(root).join(".keys.json.icloud").exists() || has_items {
                return Err("证件夹的密钥文件还没从 iCloud 下载完，请稍等一会儿再试".into());
            }
            Ok(None)
        }
    }
}

fn save_keys(root: &Path, k: &Keys) -> Result<(), String> {
    fs::create_dir_all(dir(root)).map_err(|e| e.to_string())?;
    let text = serde_json::to_string_pretty(k).map_err(|e| e.to_string())?;
    cached_write(root, &dir(root).join("keys.json"), text.as_bytes())
}

fn password_kek(k: &Keys, password: &str) -> Result<Key, String> {
    let salt = B64.decode(&k.kdf.salt).map_err(|e| e.to_string())?;
    argon(password, &salt, k.kdf.m, k.kdf.t, k.kdf.p)
}

fn new_kdf() -> Kdf {
    Kdf {
        alg: "argon2id".into(),
        salt: B64.encode(random::<16>()),
        m: ARGON_M,
        t: ARGON_T,
        p: ARGON_P,
    }
}

fn check_password(p: &str) -> Result<(), String> {
    if p.chars().count() < 8 {
        return Err("主密码至少 8 位".into());
    }
    Ok(())
}

fn set_dek(k: Key) {
    *DEK.lock().unwrap() = Some(k);
}

fn current_dek() -> Result<Key, String> {
    DEK.lock()
        .unwrap()
        .clone()
        .ok_or_else(|| "证件夹已锁定".to_string())
}

// ---------------- 状态、设置、解锁 ----------------

#[derive(Serialize)]
pub struct Status {
    pub exists: bool,
    pub unlocked: bool,
    pub hint: String,
}

pub fn status(root: &Path) -> Result<Status, String> {
    let keys = load_keys(root)?;
    Ok(Status {
        exists: keys.is_some(),
        unlocked: current_dek().is_ok(),
        hint: keys.map(|k| k.hint).unwrap_or_default(),
    })
}

/// 第一次使用：设主密码，返回恢复密钥（只显示这一次）
pub fn setup(root: &Path, password: &str, hint: &str) -> Result<String, String> {
    check_password(&password)?;
    if load_keys(root)?.is_some() {
        return Err("证件夹已经设置过".into());
    }
    let dek: Key = Zeroizing::new(random::<32>());
    let rk = Zeroizing::new(random::<20>());
    let kdf = new_kdf();
    let salt = B64.decode(&kdf.salt).unwrap();
    let kek = argon(&password, &salt, kdf.m, kdf.t, kdf.p)?;
    let keys = Keys {
        version: 1,
        by_password: wrap(&kek, &dek)?,
        by_recovery: wrap(&recovery_kek(&rk), &dek)?,
        kdf,
        hint: hint.into(),
    };
    save_keys(root, &keys)?;
    set_dek(dek);
    Ok(format_recovery(&rk))
}

pub fn unlock(root: &Path, password: &str) -> Result<(), String> {
    let keys = load_keys(root)?.ok_or("还没有设置证件夹")?;
    let kek = password_kek(&keys, &password)?;
    let dek = unwrap(&kek, &keys.by_password).ok_or("密码不正确")?;
    set_dek(dek);
    Ok(())
}

/// 忘记密码：用恢复密钥解开，并设新密码
pub fn recover(root: &Path, recovery: &str, password: &str, hint: &str) -> Result<(), String> {
    check_password(&password)?;
    let mut keys = load_keys(root)?.ok_or("还没有设置证件夹")?;
    let rk = Zeroizing::new(parse_recovery(&recovery).ok_or("恢复密钥格式不对")?);
    let dek = unwrap(&recovery_kek(&rk), &keys.by_recovery).ok_or("恢复密钥不正确")?;
    keys.kdf = new_kdf();
    let kek = password_kek(&keys, &password)?;
    keys.by_password = wrap(&kek, &dek)?;
    keys.hint = hint.into();
    save_keys(root, &keys)?;
    set_dek(dek);
    Ok(())
}

pub fn change_password(root: &Path, old: &str, password: &str, hint: &str) -> Result<(), String> {
    check_password(&password)?;
    let mut keys = load_keys(root)?.ok_or("还没有设置证件夹")?;
    let old_kek = password_kek(&keys, &old)?;
    let dek = unwrap(&old_kek, &keys.by_password).ok_or("原密码不正确")?;
    keys.kdf = new_kdf();
    let new_kek = password_kek(&keys, &password)?;
    keys.by_password = wrap(&new_kek, &dek)?;
    keys.hint = hint.into();
    save_keys(root, &keys)
}

/// 生成新的恢复密钥，旧的立即失效（需要已解锁）
pub fn new_recovery(root: &Path) -> Result<String, String> {
    let dek = current_dek()?;
    let mut keys = load_keys(root)?.ok_or("还没有设置证件夹")?;
    let rk = Zeroizing::new(random::<20>());
    keys.by_recovery = wrap(&recovery_kek(&rk), &dek)?;
    save_keys(root, &keys)?;
    Ok(format_recovery(&rk))
}

pub fn lock() {
    if let Some(mut k) = DEK.lock().unwrap().take() {
        k.zeroize();
    }
}

/// 把数据密钥交给系统钥匙串，用来做指纹 / 面容解锁（要先解锁）。调用方负责只存进受生物识别保护的地方
pub fn export_key() -> Result<Zeroizing<String>, String> {
    Ok(Zeroizing::new(B64.encode(current_dek()?.as_ref())))
}

/// 用钥匙串里取回的数据密钥解锁。会先拿它解一个条目试试：笔记库换过、证件夹重设过，旧密钥就对不上了
pub fn unlock_with_key(root: &Path, key: &str) -> Result<(), String> {
    let raw = Zeroizing::new(B64.decode(key.as_bytes()).map_err(|e| e.to_string())?);
    let k: Key = Zeroizing::new(raw.as_slice().try_into().map_err(|_| "快速解锁的密钥损坏，请用主密码解锁")?);
    load_keys(root)?.ok_or("还没有设置证件夹")?;
    let mut seen = 0;
    for e in fs::read_dir(dir(root).join("items")).into_iter().flatten().flatten() {
        let Ok(text) = cached_read(root, &e.path()) else { continue };
        if serde_json::from_slice::<ItemFile>(&text).is_err() {
            continue;
        }
        if read_item(&k, &String::from_utf8_lossy(&text)).is_some() {
            set_dek(k);
            return Ok(());
        }
        seen += 1;
        // 个别条目可能坏了，多试几个
        if seen == 5 {
            break;
        }
    }
    if seen > 0 {
        return Err("快速解锁的密钥已经对不上了，请用主密码解锁".into());
    }
    set_dek(k);
    Ok(())
}

// ---------------- 条目 ----------------

#[derive(Serialize, Deserialize)]
struct ItemFile {
    v: u32,
    id: String,
    iv: String,
    data: String,
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= 64 && id.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
}

fn item_aad(id: &str) -> Vec<u8> {
    format!("item:{id}").into_bytes()
}

fn read_item(dek: &[u8; 32], text: &str) -> Option<(String, Value)> {
    let f: ItemFile = serde_json::from_str(text).ok()?;
    let iv = B64.decode(&f.iv).ok()?;
    let ct = B64.decode(&f.data).ok()?;
    let plain = decrypt(dek, &item_aad(&f.id), &iv, &ct).ok()?;
    let v: Value = serde_json::from_slice(&plain).ok()?;
    Some((f.id, v))
}

fn write_item(root: &Path, dek: &[u8; 32], id: &str, item: &Value) -> Result<(), String> {
    let d = dir(root).join("items");
    fs::create_dir_all(&d).map_err(|e| e.to_string())?;
    let plain = Zeroizing::new(serde_json::to_vec(item).map_err(|e| e.to_string())?);
    let (iv, ct) = encrypt(dek, &item_aad(id), &plain)?;
    let f = ItemFile {
        v: 1,
        id: id.into(),
        iv: B64.encode(iv),
        data: B64.encode(ct),
    };
    cached_write(
        root,
        &d.join(format!("{id}.json")),
        serde_json::to_string(&f).map_err(|e| e.to_string())?.as_bytes(),
    )
}

fn updated(v: &Value) -> u64 {
    v["updated"].as_u64().unwrap_or(0)
}

/// 解密全部条目（不含已删除）。同步冲突留下的副本按 id 合并，保留较新的那份。
pub fn list(root: &Path) -> Result<Vec<Value>, String> {
    let dek = current_dek()?;
    let d = dir(root).join("items");
    let Ok(rd) = fs::read_dir(&d) else {
        return Ok(vec![]);
    };
    let mut best: HashMap<String, (Value, PathBuf)> = HashMap::new();
    let mut extra: Vec<PathBuf> = vec![];
    for e in rd.flatten() {
        let p = e.path();
        if p.extension().and_then(|x| x.to_str()) != Some("json") {
            continue;
        }
        let Ok(text) = cached_read(root, &p).map(|b| String::from_utf8_lossy(&b).into_owned()) else { continue };
        let Some((id, v)) = read_item(&dek, &text) else { continue };
        match best.get(&id) {
            Some((old, _)) if updated(old) >= updated(&v) => extra.push(p),
            _ => {
                if let Some((_, old_p)) = best.insert(id, (v, p)) {
                    extra.push(old_p);
                }
            }
        }
    }
    // 收拾冲突副本：较新的内容写回 <id>.json，多余的文件删掉
    for (id, (v, p)) in &best {
        let canonical = d.join(format!("{id}.json"));
        if *p != canonical {
            write_item(root, &dek, id, v)?;
            // 内容已经在 <id>.json 里了，这一份才能删
            let _ = fs::remove_file(p);
        }
    }
    for p in extra {
        let name_is_canonical = best
            .iter()
            .any(|(id, _)| p == d.join(format!("{id}.json")));
        if !name_is_canonical {
            let _ = fs::remove_file(p);
        }
    }
    let mut out: Vec<Value> = best
        .into_values()
        .map(|(v, _)| v)
        .filter(|v| !v["deleted"].as_bool().unwrap_or(false))
        .collect();
    out.sort_by_key(|v| std::cmp::Reverse(updated(v)));
    Ok(out)
}

/// 新建或保存条目，返回带上修改时间的条目
pub fn save(root: &Path, mut item: Value) -> Result<Value, String> {
    let dek = current_dek()?;
    let id = item["id"].as_str().unwrap_or_default().to_string();
    if !valid_id(&id) {
        return Err("条目 id 不合法".into());
    }
    let t = now_ms();
    if item.get("created").and_then(|c| c.as_u64()).is_none() {
        item["created"] = t.into();
    }
    item["updated"] = t.into();
    write_item(root, &dek, &id, &item)?;
    Ok(item)
}

/// 删除条目：留下墓碑让其它设备也删掉，附件一起删
pub fn delete(root: &Path, id: &str, files: &[String]) -> Result<(), String> {
    let dek = current_dek()?;
    if !valid_id(id) {
        return Err("条目 id 不合法".into());
    }
    let tomb = serde_json::json!({ "id": id, "deleted": true, "updated": now_ms() });
    write_item(root, &dek, id, &tomb)?;
    for f in files {
        if valid_id(&f) {
            let _ = fs::remove_file(dir(root).join("files").join(format!("{f}.enc")));
        }
    }
    Ok(())
}

// ---------------- 附件 ----------------

fn file_aad(id: &str) -> Vec<u8> {
    format!("file:{id}").into_bytes()
}

/// 加密保存附件（证件照、合同 PDF 等），原始字节走请求体；返回附件 id
pub fn attach(root: &Path, bytes: &[u8]) -> Result<String, String> {
    let dek = current_dek()?;
    let id = {
        let r = random::<16>();
        r.iter().map(|b| format!("{b:02x}")).collect::<String>()
    };
    let (iv, ct) = encrypt(&dek, &file_aad(&id), bytes)?;
    let d = dir(root).join("files");
    fs::create_dir_all(&d).map_err(|e| e.to_string())?;
    let mut out = Vec::with_capacity(4 + 12 + ct.len());
    out.extend_from_slice(FILE_MAGIC);
    out.extend_from_slice(&iv);
    out.extend_from_slice(&ct);
    cached_write(root, &d.join(format!("{id}.enc")), &out)?;
    Ok(id)
}

pub fn read_file(root: &Path, id: &str) -> Result<Zeroizing<Vec<u8>>, String> {
    let dek = current_dek()?;
    if !valid_id(id) {
        return Err("附件 id 不合法".into());
    }
    let raw = cached_read(root, &dir(root).join("files").join(format!("{id}.enc")))
        .map_err(|_| "附件还没同步过来，或已被删除".to_string())?;
    if raw.len() < 16 || &raw[..4] != FILE_MAGIC {
        return Err("附件文件损坏".into());
    }
    decrypt(&dek, &file_aad(id), &raw[4..16], &raw[16..]).map_err(|_| "附件解不开".to_string())
}

pub fn is_unlocked() -> bool {
    current_dek().is_ok()
}

pub fn remove_file(root: &Path, id: &str) -> Result<(), String> {
    current_dek()?;
    if valid_id(id) {
        let _ = fs::remove_file(dir(root).join("files").join(format!("{id}.enc")));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_key_roundtrip() {
        let rk = [0xA5u8; 20];
        let text = format_recovery(&rk);
        assert_eq!(text.len(), 32 + 7);
        assert_eq!(parse_recovery(&text), Some(rk));
        assert_eq!(parse_recovery(&text.to_lowercase().replace('-', " ")), Some(rk));
        assert_eq!(parse_recovery("too-short"), None);
    }

    #[test]
    fn dek_wrap_rejects_wrong_key() {
        let dek = [9u8; 32];
        let w = wrap(&[1u8; 32], &dek).unwrap();
        assert_eq!(unwrap(&[1u8; 32], &w).as_deref(), Some(&dek));
        assert!(unwrap(&[2u8; 32], &w).is_none());
    }

    #[test]
    fn item_bound_to_its_id() {
        let dek = [3u8; 32];
        let (iv, ct) = encrypt(&dek, &item_aad("a"), b"{\"x\":1}").unwrap();
        let file = |id: &str| {
            serde_json::to_string(&ItemFile {
                v: 1,
                id: id.into(),
                iv: B64.encode(iv),
                data: B64.encode(&ct),
            })
            .unwrap()
        };
        assert!(read_item(&dek, &file("a")).is_some());
        // 把 a 的密文改名成 b：认证失败
        assert!(read_item(&dek, &file("b")).is_none());
    }

    #[test]
    fn ids_are_path_safe() {
        assert!(valid_id("3f2a-9c"));
        assert!(!valid_id("../keys"));
        assert!(!valid_id(""));
    }

    #[test]
    fn whole_life_of_a_vault() {
        let _turn = crate::index::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("cn-safe-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        assert!(!status(&root).unwrap().exists);
        let recovery = setup(&root, "correct horse", "提示").unwrap();
        let item = save(&root, serde_json::json!({ "id": "a1", "type": "login", "title": "邮箱", "fields": { "password": "s3cret" } })).unwrap();
        assert!(item["updated"].as_u64().unwrap() > 0);
        let photo = attach(&root, b"photo bytes").unwrap();
        // 磁盘上看不到明文
        let on_disk = fs::read(dir(&root).join("items/a1.json")).unwrap();
        assert!(!String::from_utf8_lossy(&on_disk).contains("s3cret"));
        assert!(!fs::read(dir(&root).join(format!("files/{photo}.enc"))).unwrap().windows(5).any(|w| w == b"photo"));

        let key = export_key().unwrap();
        lock();
        assert!(list(&root).is_err() && read_file(&root, &photo).is_err() && export_key().is_err());
        assert!(unlock(&root, "wrong password").is_err());
        unlock(&root, "correct horse").unwrap();
        assert_eq!(list(&root).unwrap()[0]["fields"]["password"], "s3cret");
        assert_eq!(read_file(&root, &photo).unwrap().as_slice(), b"photo bytes");

        // 指纹解锁：钥匙串里的密钥能用；对不上的不收
        lock();
        assert!(unlock_with_key(&root, &B64.encode([7u8; 32])).is_err() && !is_unlocked());
        unlock_with_key(&root, &key).unwrap();

        // 换密码、用恢复密钥重设，条目都还在
        change_password(&root, "correct horse", "battery staple", "").unwrap();
        lock();
        assert!(unlock(&root, "correct horse").is_err());
        recover(&root, &recovery, "third password", "").unwrap();
        assert_eq!(list(&root).unwrap().len(), 1);

        // iCloud 冲突副本：留较新的，收拾成一个文件
        let newer = save(&root, serde_json::json!({ "id": "a1", "type": "login", "title": "邮箱（改）", "fields": {} })).unwrap();
        fs::rename(dir(&root).join("items/a1.json"), dir(&root).join("items/a1 2.json")).unwrap();
        fs::write(dir(&root).join("items/a1.json"), &on_disk).unwrap();
        let merged = list(&root).unwrap();
        assert_eq!((merged.len(), &merged[0]["title"]), (1, &newer["title"]));
        assert!(!dir(&root).join("items/a1 2.json").exists());

        // 密钥文件读不到（还没从 iCloud 下载）：不能当成没设置过
        lock();
        let keys = dir(&root).join("keys.json");
        fs::rename(&keys, root.join("away")).unwrap();
        assert!(status(&root).is_err() && setup(&root, "new password", "").is_err() && !keys.exists());
        fs::rename(root.join("away"), &keys).unwrap();
        unlock(&root, "third password").unwrap();
        delete(&root, "a1", &[photo.clone()]).unwrap();
        assert!(list(&root).unwrap().is_empty() && read_file(&root, &photo).is_err());
        lock();
        let _ = fs::remove_dir_all(&root);
    }
}

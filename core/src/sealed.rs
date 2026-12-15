//! 加密笔记（v2），和桌面版前端 `src/crypto.ts` 是同一种格式，两边加密的笔记互相能解开。
//!
//! 随机的 256 位数据密钥加密所有笔记；数据密钥再包装两份：密码（Argon2id）和恢复密钥（HKDF）。
//! 配置在笔记库的 `.cloudnotebook/lock.json`，跟着同步。解锁后数据密钥只留在内存里，不交给界面。

use aes_gcm::aead::{Aead, KeyInit};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use hmac::{Hmac, KeyInit as _, Mac};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use std::path::Path;
use std::sync::Mutex;
use zeroize::Zeroizing;

type Key = Zeroizing<[u8; 32]>;
static KEY: Mutex<Option<Key>> = Mutex::new(None);

const FILE: &str = ".cloudnotebook/lock.json";
const MARK: &str = "<!-- cloudnotebook:locked ";

#[derive(Serialize, Deserialize, Clone)]
struct Sealed {
    iv: String,
    data: String,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
struct Kdf {
    salt: String,
    memory_kib: u32,
    iterations: u32,
    parallelism: u32,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Config {
    version: u32,
    kdf: Kdf,
    by_password: Sealed,
    recovery_salt: String,
    by_recovery: Sealed,
    #[serde(skip_serializing_if = "Option::is_none")]
    hint: Option<String>,
    /// 这里不认识的字段（比如旧版迁移信息）原样留着
    #[serde(flatten)]
    rest: serde_json::Map<String, serde_json::Value>,
}

#[derive(Serialize)]
pub struct Status {
    /// 这个笔记库设过密码
    pub configured: bool,
    pub unlocked: bool,
    pub hint: Option<String>,
}

fn random<const N: usize>() -> [u8; N] {
    let mut b = [0u8; N];
    rand::rngs::OsRng.fill_bytes(&mut b);
    b
}

fn encrypt(key: &[u8; 32], plain: &[u8]) -> Result<Sealed, String> {
    let iv = random::<12>();
    let data = Aes256Gcm::new(key.into()).encrypt(Nonce::from_slice(&iv), plain).map_err(|_| "加密失败")?;
    Ok(Sealed { iv: B64.encode(iv), data: B64.encode(data) })
}

fn decrypt(key: &[u8; 32], s: &Sealed) -> Option<Zeroizing<Vec<u8>>> {
    let iv = B64.decode(&s.iv).ok().filter(|v| v.len() == 12)?;
    let data = B64.decode(&s.data).ok()?;
    Aes256Gcm::new(key.into()).decrypt(Nonce::from_slice(&iv), data.as_slice()).ok().map(Zeroizing::new)
}

fn to_key(bytes: &[u8]) -> Option<Key> {
    bytes.try_into().ok().map(Zeroizing::new)
}

fn password_key(password: &str, kdf: &Kdf) -> Result<Key, String> {
    // 参数来自同步下来的文件：限制上限，免得一个坏文件把内存吃光
    if !(8..=1024 * 1024).contains(&kdf.memory_kib) || !(1..=20).contains(&kdf.iterations) || !(1..=8).contains(&kdf.parallelism) {
        return Err("加密配置里的参数不正常".into());
    }
    let salt = B64.decode(&kdf.salt).map_err(|e| e.to_string())?;
    let params = argon2::Params::new(kdf.memory_kib, kdf.iterations, kdf.parallelism, Some(32)).map_err(|e| e.to_string())?;
    let mut out: Key = Zeroizing::new([0u8; 32]);
    argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params)
        .hash_password_into(password.as_bytes(), &salt, out.as_mut())
        .map_err(|e| e.to_string())?;
    Ok(out)
}

/// HKDF-SHA256，只取一块（32 字节），和前端 WebCrypto 的 HKDF 一致
fn recovery_key(recovery: &[u8; 16], salt: &[u8]) -> Key {
    let mac = |key: &[u8], parts: &[&[u8]]| -> [u8; 32] {
        let mut m = Hmac::<Sha256>::new_from_slice(key).expect("HMAC 接受任意长度的密钥");
        parts.iter().for_each(|p| m.update(p));
        m.finalize().into_bytes().into()
    };
    let prk = mac(salt, &[recovery]);
    Zeroizing::new(mac(&prk, &[b"cloudnotebook-recovery", &[1]]))
}

const B32: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// 恢复密钥显示成 Crockford Base32，四个一组
fn format_recovery(bytes: &[u8; 16]) -> String {
    let (mut bits, mut value, mut out) = (0u32, 0u32, String::new());
    for b in bytes {
        value = (value << 8) | u32::from(*b);
        bits += 8;
        while bits >= 5 {
            out.push(B32[((value >> (bits - 5)) & 31) as usize] as char);
            bits -= 5;
        }
        value &= (1 << bits) - 1;
    }
    if bits > 0 {
        out.push(B32[((value << (5 - bits)) & 31) as usize] as char);
    }
    out.as_bytes().chunks(4).map(|c| std::str::from_utf8(c).unwrap_or_default()).collect::<Vec<_>>().join("-")
}

fn load(root: &Path) -> Result<Option<Config>, String> {
    let Ok(text) = crate::library::read(root, FILE) else { return Ok(None) };
    let v: serde_json::Value = serde_json::from_str(&text).map_err(|e| format!("加密配置读不出来：{e}"))?;
    if v["version"] != 2 {
        return Err("这个笔记库用的是旧版加密格式，请先在 Mac 上解锁一次，会自动升级".into());
    }
    serde_json::from_value(v).map(Some).map_err(|e| format!("加密配置读不出来：{e}"))
}

fn hold(k: Option<Key>) {
    *KEY.lock().unwrap_or_else(|e| e.into_inner()) = k;
}

fn key() -> Result<Key, String> {
    KEY.lock().unwrap_or_else(|e| e.into_inner()).clone().ok_or_else(|| "笔记已锁定，请先输入密码".into())
}

pub fn status(root: &Path) -> Result<Status, String> {
    let c = load(root)?;
    Ok(Status { configured: c.is_some(), unlocked: key().is_ok(), hint: c.and_then(|c| c.hint) })
}

/// 第一次设密码。返回恢复密钥，只有这一次能看到
pub fn setup(root: &Path, password: &str, hint: Option<String>) -> Result<String, String> {
    // 文件在但读不出来时也不能重设：会让已有的加密笔记永远解不开
    if root.join(FILE).exists() || load(root)?.is_some() {
        return Err("这个笔记库已经设过密码".into());
    }
    if password.chars().count() < 8 {
        return Err("密码至少 8 位".into());
    }
    let dek: Key = Zeroizing::new(random());
    let kdf = Kdf { salt: B64.encode(random::<16>()), memory_kib: 64 * 1024, iterations: 3, parallelism: 1 };
    let recovery = random::<16>();
    let salt = random::<16>();
    let config = Config {
        version: 2,
        by_password: encrypt(&*password_key(password, &kdf)?, dek.as_ref())?,
        kdf,
        recovery_salt: B64.encode(salt),
        by_recovery: encrypt(&*recovery_key(&recovery, &salt), dek.as_ref())?,
        hint: hint.filter(|h| !h.is_empty()),
        rest: Default::default(),
    };
    crate::library::write(root, FILE, &serde_json::to_string_pretty(&config).map_err(|e| e.to_string())?)?;
    hold(Some(dek));
    Ok(format_recovery(&recovery))
}

/// 密码对就解锁并返回 true，不对返回 false
pub fn unlock(root: &Path, password: &str) -> Result<bool, String> {
    let c = load(root)?.ok_or("这个笔记库还没有设过密码")?;
    let dek = decrypt(&*password_key(password, &c.kdf)?, &c.by_password).and_then(|b| to_key(&b));
    let ok = dek.is_some();
    if ok {
        hold(dek);
    }
    Ok(ok)
}

pub fn lock() {
    hold(None);
}

pub fn is_sealed(md: &str) -> bool {
    md.contains(MARK)
}

/// 明文 → 加密后的笔记文件（仍是合法 Markdown：标题和提示是明文，密文在注释里）
pub fn seal(md: &str) -> Result<String, String> {
    let title = md.lines().find_map(|l| l.strip_prefix("# ")).map(str::trim).filter(|t| !t.is_empty()).unwrap_or("加密笔记");
    let s = encrypt(&*key()?, md.as_bytes())?;
    Ok(format!(
        "# {title}\n\n> 这篇笔记已加密，请在 Cloud Notebook 中输入密码查看。\n\n{MARK}v2 iv={} data={} -->\n",
        s.iv, s.data
    ))
}

pub fn unseal(envelope: &str) -> Result<String, String> {
    let at = envelope.find(MARK).ok_or("不是有效的加密笔记")?;
    let mut parts = envelope[at + MARK.len()..].split_whitespace();
    let version = parts.next();
    let iv = parts.next().and_then(|p| p.strip_prefix("iv=")).ok_or("不是有效的加密笔记")?;
    let data = parts.next().and_then(|p| p.strip_prefix("data=")).ok_or("不是有效的加密笔记")?;
    if version != Some("v2") {
        return Err("这篇笔记用的是旧版加密格式，请先在 Mac 上解锁一次，会自动升级".into());
    }
    let plain = decrypt(&*key()?, &Sealed { iv: iv.into(), data: data.into() }).ok_or("解不开这篇笔记：密钥不匹配或内容损坏")?;
    String::from_utf8(plain.to_vec()).map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 固定数据由桌面版同样的算法（Node 的 WebCrypto + Argon2id）生成，保证两边格式一致
    #[test]
    fn hkdf_matches_webcrypto() {
        let rk: [u8; 16] = std::array::from_fn(|i| i as u8);
        let salt: [u8; 16] = std::array::from_fn(|i| 100 + i as u8);
        let hex: String = recovery_key(&rk, &salt).iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, include_str!("../testdata/hkdf.txt").trim());
        assert_eq!(format_recovery(&rk), include_str!("../testdata/recovery.txt").trim());
    }

    #[test]
    fn setup_unlock_seal_roundtrip() {
        let _turn = crate::index::TEST_TURN.lock().unwrap_or_else(|e| e.into_inner());
        let root = std::env::temp_dir().join(format!("cn-sealed-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        assert!(!status(&root).unwrap().configured);
        assert!(setup(&root, "short", None).is_err());
        let rk = setup(&root, "correct horse", Some("提示".into())).unwrap();
        assert_eq!(rk.len(), 32);
        // 已经设过就不能再设，否则旧笔记全都解不开
        assert!(setup(&root, "another one", None).is_err());
        let md = "# 标题\n\n正文 hello";
        let env = seal(md).unwrap();
        assert!(is_sealed(&env) && !env.contains("hello") && env.starts_with("# 标题\n"));
        lock();
        assert!(unseal(&env).is_err());
        assert!(!unlock(&root, "wrong password").unwrap());
        assert!(unlock(&root, "correct horse").unwrap());
        assert_eq!(unseal(&env).unwrap(), md);
        assert_eq!(status(&root).unwrap().hint.as_deref(), Some("提示"));
        // 前端写的配置里可能有这里不认识的字段，读写后要保留
        let c: Config = serde_json::from_str(&std::fs::read_to_string(root.join(FILE)).unwrap()).unwrap();
        assert_eq!((c.version, c.kdf.memory_kib), (2, 65536));
        let _ = std::fs::remove_dir_all(&root);
    }
}

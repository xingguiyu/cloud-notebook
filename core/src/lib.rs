//! Cloud Notebook 的共用核心：不依赖任何界面框架。
//! 桌面版（`src-tauri`）直接当 Rust 库用，原生版（`apple`）经 `ffi` 调用。

pub mod docs;
pub mod ffi;
pub mod i18n;
pub mod icloud;
pub mod index;
pub mod library;
pub mod mcp;
pub mod safe;
pub mod sealed;
pub mod tasks;

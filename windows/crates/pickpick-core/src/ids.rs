// version: 1.0
// author: wilbur
// decription: 图库 ID 与照片 ID 的 SHA-256

//! 图库 ID 与照片 ID。SHA-256，字段按 UTF-8 长度前缀拼接。
//!
//! 长度是 `u64` little-endian。Mac `stableIdentity` 用的是 big-endian；
//! 方案只写了“长度前缀”，端序按本任务指定的 little-endian。
//! 相对路径先把 `/` 换成 `\`，再做 ASCII 小写，然后排序。不使用区域设置。

use sha2::{Digest, Sha256};

pub fn library_id(final_path: &str) -> String {
    let folded = final_path.to_ascii_lowercase();
    hash_fields(&[folded.as_str()])
}

pub fn photo_id<S: AsRef<str>>(library_id: &str, relative_paths: &[S]) -> String {
    let mut names: Vec<String> = relative_paths
        .iter()
        .map(|path| normalize_relative_path(path.as_ref()))
        .collect();
    names.sort();
    let mut fields = Vec::with_capacity(1 + names.len());
    fields.push(library_id.to_string());
    fields.extend(names);
    let refs: Vec<&str> = fields.iter().map(String::as_str).collect();
    hash_fields(&refs)
}

pub fn normalize_relative_path(path: &str) -> String {
    path.replace('/', "\\").to_ascii_lowercase()
}

fn hash_fields(fields: &[&str]) -> String {
    let mut hasher = Sha256::new();
    for field in fields {
        let bytes = field.as_bytes();
        hasher.update((bytes.len() as u64).to_le_bytes());
        hasher.update(bytes);
    }
    to_hex(hasher.finalize().as_slice())
}

fn to_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn photo_id_is_stable_under_case_separator_and_order() {
        let library = library_id(r"\\?\Volume{ABC}\Photos");
        assert_eq!(library, library_id(r"\\?\volume{abc}\photos"));
        assert_ne!(library, library_id(r"\\?\Volume{OTHER}\Photos"));
        assert_eq!(library.len(), 64);

        let first = photo_id(library.as_str(), &["Trip/IMG.JPG", "Trip/IMG.RW2"]);
        let second = photo_id(library.as_str(), &["trip\\img.rw2", "TRIP/img.jpg"]);
        assert_eq!(first, second);
        assert_eq!(first.len(), 64);
        assert!(first
            .chars()
            .all(|ch| ch.is_ascii_hexdigit() && !ch.is_ascii_uppercase()));

        let only_jpeg = photo_id(library.as_str(), &["Trip/IMG.JPG"]);
        assert_ne!(first, only_jpeg);
        let other_library = photo_id("other-library", &["Trip/IMG.JPG", "Trip/IMG.RW2"]);
        assert_ne!(first, other_library);
    }
}

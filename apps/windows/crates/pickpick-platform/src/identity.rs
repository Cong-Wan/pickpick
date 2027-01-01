// version: 1.1
// author: wilbur
// decription: 卷序列号、128 位文件身份与 exFAT 回退

//! Windows 没有 inode。文件身份是卷序列号加 `FILE_ID_128`。
//!
//! `FILE_ID_128` 按小端读成 `u128`，低 64 位是 NTFS 上的传统文件号。
//! 清单里的 `FileVersion.inode` 只放得下这低 64 位，高 64 位留在 `FileIdentity`，
//! 并进入 `content_version`。复核比的是完整 128 位，不是只比 inode。
//! exFAT 卷不支持 `FileIdInfo`，改用 `GetFileInformationByHandle` 的 64 位文件号。

use pickpick_core::{FileInstant, FileVersion};
use sha2::{Digest, Sha256};
use windows_sys::Win32::Foundation::{GetLastError, HANDLE};
use windows_sys::Win32::Storage::FileSystem::{
    GetFileInformationByHandle, GetFileInformationByHandleEx, FileIdInfo, BY_HANDLE_FILE_INFORMATION, FILE_ID_INFO,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct FileIdentity {
    pub volume_serial: u64,
    pub file_id: u128,
}

#[allow(non_snake_case)]
pub fn readFileIdentity(handle: HANDLE) -> Result<FileIdentity, u32> {
    let mut extended = unsafe { std::mem::zeroed::<FILE_ID_INFO>() };
    let extendedOk = unsafe {
        GetFileInformationByHandleEx(
            handle,
            FileIdInfo,
            (&mut extended as *mut FILE_ID_INFO).cast(),
            std::mem::size_of::<FILE_ID_INFO>() as u32,
        )
    };
    if extendedOk != 0 {
        return Ok(FileIdentity::from_bytes(extended.VolumeSerialNumber, &extended.FileId.Identifier));
    }
    let mut legacy = unsafe { std::mem::zeroed::<BY_HANDLE_FILE_INFORMATION>() };
    let legacyOk = unsafe { GetFileInformationByHandle(handle, &mut legacy) };
    if legacyOk == 0 {
        return Err(unsafe { GetLastError() });
    }
    let index = ((legacy.nFileIndexHigh as u64) << 32) | legacy.nFileIndexLow as u64;
    Ok(FileIdentity {
        volume_serial: legacy.dwVolumeSerialNumber as u64,
        file_id: index as u128,
    })
}

impl FileIdentity {
    pub fn from_bytes(volume_serial: u64, file_id: &[u8; 16]) -> Self {
        Self {
            volume_serial,
            file_id: u128::from_le_bytes(*file_id),
        }
    }

    pub fn low_inode(self) -> u64 {
        self.file_id as u64
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DirectoryIdentity {
    /// `GetFinalPathNameByHandle` 的卷 GUID 路径，图库 ID 用它，不用盘符。
    pub final_path: String,
    /// 打开句柄时用的 `\\?\` 路径。复核重新打开走这里。
    pub open_path: String,
    /// 去掉 `\\?\` 前缀后给界面看的路径。
    pub display_path: String,
    pub volume_serial: u64,
    pub file_id: u128,
}

impl DirectoryIdentity {
    pub fn identity(&self) -> FileIdentity {
        FileIdentity {
            volume_serial: self.volume_serial,
            file_id: self.file_id,
        }
    }
}

pub fn content_version(
    identity: FileIdentity,
    byte_size: u64,
    modified: Option<FileInstant>,
    changed: Option<FileInstant>,
) -> u64 {
    let fields = [
        identity.volume_serial.to_string(),
        format!("{:032x}", identity.file_id),
        "0".to_string(),
        byte_size.to_string(),
        instant_field(modified),
        instant_field(changed),
    ];
    let refs: Vec<&str> = fields.iter().map(String::as_str).collect();
    digest_prefix(&refs)
}

pub fn file_version(
    identity: FileIdentity,
    byte_size: u64,
    modified: Option<FileInstant>,
    changed: Option<FileInstant>,
) -> FileVersion {
    FileVersion {
        device: identity.volume_serial,
        inode: identity.low_inode(),
        file_type: 0,
        byte_size,
        modified,
        changed,
    }
}

fn instant_field(instant: Option<FileInstant>) -> String {
    match instant {
        Some(instant) => format!("{}.{}", instant.seconds, instant.nanoseconds),
        None => "-".to_string(),
    }
}

/// 长度前缀是小端，和照片 ID 一样。摘要前 8 个字节按大端收成 `u64`。
fn digest_prefix(fields: &[&str]) -> u64 {
    let mut hasher = Sha256::new();
    for field in fields {
        let bytes = field.as_bytes();
        hasher.update((bytes.len() as u64).to_le_bytes());
        hasher.update(bytes);
    }
    let digest = hasher.finalize();
    let mut prefix = [0u8; 8];
    prefix.copy_from_slice(&digest[..8]);
    u64::from_be_bytes(prefix)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identity_keeps_all_128_bits_and_version_changes_with_them() {
        let low = FileIdentity {
            volume_serial: 0x1122_3344,
            file_id: 0x00AB,
        };
        let high = FileIdentity {
            volume_serial: low.volume_serial,
            file_id: (1u128 << 64) | 0x00AB,
        };
        assert_eq!(low.low_inode(), high.low_inode());
        assert_ne!(low, high);
        let modified = Some(FileInstant {
            seconds: 10,
            nanoseconds: 20,
        });
        assert_ne!(
            content_version(low, 4, modified, None),
            content_version(high, 4, modified, None)
        );
        assert_ne!(
            content_version(low, 4, modified, None),
            content_version(low, 5, modified, None)
        );
        let version = file_version(high, 4, modified, None);
        assert_eq!(version.device, high.volume_serial);
        assert_eq!(version.inode, 0x00AB);
        let mut bytes = [0u8; 16];
        bytes[0] = 0x11;
        bytes[8] = 0x22;
        let parsed = FileIdentity::from_bytes(7, &bytes);
        assert_eq!(parsed.volume_serial, 7);
        assert_eq!(parsed.low_inode(), 0x11);
        assert_eq!(parsed.file_id, (0x22u128 << 64) | 0x11);
    }
}

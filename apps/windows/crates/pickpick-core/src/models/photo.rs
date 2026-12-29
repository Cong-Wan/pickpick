// version: 1.0
// author: wilbur
// decription: 照片、源文件、拍摄时间与已接受图库

//! 对齐 `photoModels.swift` 的清单数据。没有文件 I/O。
//!
//! `day_key` 在来源缺失时是空字符串。分区用的日期还要求年月日都大于 0，
//! 那个判断在 `partition_day_key`，不要和这里混成一个函数。

use crate::ids::SessionId;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileKind {
    Jpeg,
    Other,
    Raw,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FileInstant {
    pub seconds: i64,
    pub nanoseconds: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FileVersion {
    pub device: u64,
    pub inode: u64,
    pub file_type: u32,
    pub byte_size: u64,
    pub modified: Option<FileInstant>,
    pub changed: Option<FileInstant>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SourceFile {
    pub path: String,
    pub relative_name: String,
    pub kind: FileKind,
    pub version: FileVersion,
    pub content_version: u64,
    pub pixel_width: i32,
    pub pixel_height: i32,
    pub exif_orientation: i32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TimeSource {
    RawCapture,
    JpegCapture,
    OtherMetadata,
    FileModified,
    Missing,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CaptureTime {
    pub source: TimeSource,
    pub year: i32,
    pub month: i32,
    pub day: i32,
    pub hour: i32,
    pub minute: i32,
    pub second: i32,
    pub nanosecond: i32,
    pub utc_offset_minutes: Option<i32>,
}

impl CaptureTime {
    pub fn missing() -> Self {
        Self {
            source: TimeSource::Missing,
            year: 0,
            month: 0,
            day: 0,
            hour: 0,
            minute: 0,
            second: 0,
            nanosecond: 0,
            utc_offset_minutes: None,
        }
    }

    /// 拍摄地墙上的日期。来源缺失时是空字符串，不先换成 UTC。
    pub fn day_key(self) -> String {
        if self.source == TimeSource::Missing {
            String::new()
        } else {
            format!("{:04}-{:02}-{:02}", self.year, self.month, self.day)
        }
    }

    pub fn clock(self) -> String {
        if self.source == TimeSource::Missing {
            String::new()
        } else {
            format!("{:02}:{:02}:{:02}", self.hour, self.minute, self.second)
        }
    }

    /// 有偏移时用墙上的时分秒减偏移，没有偏移就用墙上的时分秒。
    pub fn seconds_within_day(self) -> i64 {
        let offset = i64::from(self.utc_offset_minutes.unwrap_or(0));
        (i64::from(self.hour) * 60 + i64::from(self.minute) - offset) * 60 + i64::from(self.second)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SampleFrame {
    pub scene: String,
    pub frame: i32,
    pub path: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PhotoAsset {
    pub id: String,
    pub library_id: String,
    pub display_name: String,
    pub files: Vec<SourceFile>,
    pub captured: CaptureTime,
    pub sample: Option<SampleFrame>,
}

impl PhotoAsset {
    pub fn is_paired(&self) -> bool {
        self.files.len() == 2
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScanWarning {
    pub name: String,
    pub reason: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RootIdentity {
    pub path: String,
    pub device: u64,
    pub inode: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LibraryManifest {
    pub library_id: String,
    pub name: String,
    pub root: Option<RootIdentity>,
    pub sample_id: Option<String>,
    /// 导入时记下的时区标识。分区本身只用 `CaptureTime` 上的偏移。
    pub time_zone_id: String,
    pub photos: Vec<PhotoAsset>,
    pub warnings: Vec<ScanWarning>,
}

impl LibraryManifest {
    pub fn is_sample(&self) -> bool {
        self.sample_id.is_some()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AcceptedLibrary {
    pub manifest: LibraryManifest,
    pub revision: SessionId,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capture_time_keeps_wall_date_and_offset() {
        let missing = CaptureTime::missing();
        assert_eq!(missing.day_key(), "");
        assert_eq!(missing.clock(), "");
        assert_eq!(missing.seconds_within_day(), 0);

        let captured = CaptureTime {
            source: TimeSource::JpegCapture,
            year: 2024,
            month: 6,
            day: 18,
            hour: 10,
            minute: 0,
            second: 5,
            nanosecond: 20,
            utc_offset_minutes: Some(480),
        };
        assert_eq!(captured.day_key(), "2024-06-18");
        assert_eq!(captured.clock(), "10:00:05");
        assert_eq!(captured.seconds_within_day(), 7_205);
        let no_offset = CaptureTime {
            utc_offset_minutes: None,
            ..captured
        };
        assert_eq!(no_offset.seconds_within_day(), 36_005);
    }
}

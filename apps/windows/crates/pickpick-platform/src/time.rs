// version: 1.0
// author: wilbur
// decription: 七级拍摄时间与拍摄地墙上的日期

//! 优先级与 `metadataReader.resolveTime` 相同。
//!
//! 1. RAW 的 DateTimeOriginal
//! 2. JPG 的 DateTimeOriginal
//! 3. 其他普通图的 DateTimeOriginal
//! 4. DateTimeDigitized，仍是 RAW、JPG、其他
//! 5. TIFF DateTime，同样顺序
//! 6. 文件修改时间，配对时先 JPG 再 RAW
//! 7. 都没有则日期未知
//!
//! RAW 的时间来自主 IFD，不读预览 JPEG。`day_key` 直接用拍摄地墙上的年月日，
//! 不先换成 UTC。文件修改时间按导入时固定的 Windows 时区身份查询历史偏移。

use pickpick_core::{CaptureTime, FileInstant, FileKind, TimeSource};
use windows_sys::Win32::Foundation::{FILETIME, SYSTEMTIME, ERROR_SUCCESS};
use windows_sys::Win32::System::SystemServices::TIME_ZONE_ID_DAYLIGHT;
use windows_sys::Win32::System::Time::{DYNAMIC_TIME_ZONE_INFORMATION, EnumDynamicTimeZoneInformation,
    GetDynamicTimeZoneInformation, GetTimeZoneInformation, GetTimeZoneInformationForYear, SystemTimeToFileTime,
    SystemTimeToTzSpecificLocalTimeEx, TIME_ZONE_ID_INVALID};

const KIND_JPEG: i32 = 1;
const KIND_RAW: i32 = 2;
const KIND_OTHER: i32 = 3;

#[repr(C)]
struct ExifText {
    original: [u8; 32],
    original_sub: [u8; 16],
    original_offset: [u8; 16],
    digitized: [u8; 32],
    digitized_sub: [u8; 16],
    digitized_offset: [u8; 16],
    tiff: [u8; 32],
    tiff_sub: [u8; 16],
    tiff_offset: [u8; 16],
    width: u32,
    height: u32,
}

extern "C" {
    fn pickpick_exif_read_file(
        handle: windows_sys::Win32::Foundation::HANDLE,
        size: usize,
        kind: i32,
        extension: *const i8,
        out: *mut ExifText,
    ) -> i32;
    fn pickpick_exif_read(
        data: *const u8,
        size: usize,
        kind: i32,
        extension: *const i8,
        out: *mut ExifText,
    ) -> i32;
}

#[derive(Clone, Copy)]
pub struct ImportZone {
    /// Offset captured at import, used if the historical rule cannot be resolved.
    pub offset_minutes: i32,
    dynamic: Option<DYNAMIC_TIME_ZONE_INFORMATION>,
}

impl std::fmt::Debug for ImportZone {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ImportZone").field("id", &self.format_id()).field("offset_minutes", &self.offset_minutes).finish()
    }
}

impl PartialEq for ImportZone {
    fn eq(&self, other: &Self) -> bool {
        self.offset_minutes == other.offset_minutes && self.format_id() == other.format_id()
    }
}
impl Eq for ImportZone {}

impl ImportZone {
    pub fn fixed(offset_minutes: i32) -> Self {
        Self { offset_minutes, dynamic: None }
    }

    /// 导入开始时记一次。不要每张照片再读“现在”的时区。
    pub fn capture() -> Self {
        capture_zone()
    }

    /// Resolve an explicit Windows time zone without changing the system zone.
    pub fn from_windows_key(key: &str) -> Option<Self> {
        let mut index = 0;
        loop {
            let mut zone: DYNAMIC_TIME_ZONE_INFORMATION = unsafe { std::mem::zeroed() };
            if unsafe { EnumDynamicTimeZoneInformation(index, &mut zone) } != ERROR_SUCCESS { return None; }
            if zone_name(&zone) == key {
                return Some(Self { offset_minutes: -(zone.Bias + zone.StandardBias), dynamic: Some(zone) });
            }
            index += 1;
        }
    }

    pub fn format_id(self) -> String {
        if let Some(zone) = self.dynamic {
            let name = zone_name(&zone);
            if !name.is_empty() {
                return if zone.DynamicDaylightTimeDisabled != 0 { format!("{name} (DST disabled)") } else { name };
            }
        }
        let sign = if self.offset_minutes < 0 { '-' } else { '+' };
        let total = i64::from(self.offset_minutes).abs();
        format!("{sign}{:02}:{:02}", total / 60, total % 60)
    }

    fn offset_at(self, instant: FileInstant) -> i32 {
        self.dynamic.and_then(|zone| historical_offset(&zone, instant)).unwrap_or(self.offset_minutes)
    }
}

fn zone_name(zone: &DYNAMIC_TIME_ZONE_INFORMATION) -> String {
    let end = zone.TimeZoneKeyName.iter().position(|unit| *unit == 0).unwrap_or(zone.TimeZoneKeyName.len());
    String::from_utf16_lossy(&zone.TimeZoneKeyName[..end])
}

fn capture_zone() -> ImportZone {
    unsafe {
        let mut zone: DYNAMIC_TIME_ZONE_INFORMATION = std::mem::zeroed();
        let kind = GetDynamicTimeZoneInformation(&mut zone);
        if kind != TIME_ZONE_ID_INVALID {
            let bias = zone.Bias + if kind == TIME_ZONE_ID_DAYLIGHT { zone.DaylightBias } else { zone.StandardBias };
            return ImportZone { offset_minutes: -bias, dynamic: Some(zone) };
        }
        let mut current = std::mem::zeroed();
        let kind = GetTimeZoneInformation(&mut current);
        if kind == TIME_ZONE_ID_INVALID { return ImportZone::fixed(0); }
        let bias = current.Bias + if kind == TIME_ZONE_ID_DAYLIGHT { current.DaylightBias } else { current.StandardBias };
        ImportZone::fixed(-bias)
    }
}

fn historical_offset(zone: &DYNAMIC_TIME_ZONE_INFORMATION, instant: FileInstant) -> Option<i32> {
    let (year, month, day, hour, minute, second) = wall_from_unix(instant.seconds, 0);
    let utc = SYSTEMTIME {
        wYear: u16::try_from(year).ok()?, wMonth: month as u16, wDayOfWeek: 0, wDay: day as u16,
        wHour: hour as u16, wMinute: minute as u16, wSecond: second as u16, wMilliseconds: 0,
    };
    unsafe {
        if zone.DynamicDaylightTimeDisabled != 0 {
            let mut yearly = std::mem::zeroed();
            if GetTimeZoneInformationForYear(utc.wYear, zone, &mut yearly) == 0 { return None; }
            return Some(-(yearly.Bias + yearly.StandardBias));
        }
        let mut local: SYSTEMTIME = std::mem::zeroed();
        if SystemTimeToTzSpecificLocalTimeEx(zone, &utc, &mut local) == 0 { return None; }
        let mut utc_file: FILETIME = std::mem::zeroed();
        let mut local_file: FILETIME = std::mem::zeroed();
        if SystemTimeToFileTime(&utc, &mut utc_file) == 0 || SystemTimeToFileTime(&local, &mut local_file) == 0 { return None; }
        let ticks = |time: FILETIME| (i64::from(time.dwHighDateTime) << 32) | i64::from(time.dwLowDateTime);
        i32::try_from((ticks(local_file) - ticks(utc_file)) / 600_000_000).ok()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct WallStamp {
    pub year: i32,
    pub month: i32,
    pub day: i32,
    pub hour: i32,
    pub minute: i32,
    pub second: i32,
    pub nanosecond: i32,
    pub offset_minutes: Option<i32>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SourceClock {
    pub kind: FileKind,
    pub width: u32,
    pub height: u32,
    pub original: Option<WallStamp>,
    pub digitized: Option<WallStamp>,
    pub tiff: Option<WallStamp>,
    pub modified: Option<FileInstant>,
}

pub fn read_source_clock(bytes: &[u8], kind: FileKind, extension: &str, modified: Option<FileInstant>) -> SourceClock {
    read_clock(kind, extension, modified, |code, ext, text| unsafe {
        pickpick_exif_read(bytes.as_ptr(), bytes.len(), code, ext, text)
    }).expect("内存元数据读取无需文件映射")
}

// 主目录中的 RAW 拍摄时间优先级最高。只有三个相关字段均可确定时才跳过 Exiv2 对大块预览数据的读取。
pub(crate) fn read_rw2_capture(bytes: &[u8], modified: Option<FileInstant>) -> Option<SourceClock> {
    if !bytes.starts_with(b"II\x55\0\x18\0\0\0") { return None; }
    let directory = |offset: usize| {
        let count = u16::from_le_bytes(bytes.get(offset..offset + 2)?.try_into().ok()?) as usize;
        let end = offset + 2 + count * 12;
        bytes.get(end..end + 4)?;
        Some(bytes.get(offset + 2..end)?.chunks_exact(12))
    };
    let root = directory(24)?;
    let root_end = 24 + 2 + root.len() * 12 + 4;
    let mut pointers = root.filter(|entry| entry[..2] == [0x69, 0x87]);
    let pointer = pointers.next()?;
    if pointers.next().is_some() || pointer[2..8] != [4, 0, 1, 0, 0, 0] { return None; }
    let offset = u32::from_le_bytes(pointer[8..].try_into().ok()?) as usize;
    if offset < root_end { return None; }
    let (mut date, mut sub, mut zone) = (None, None, None);
    for entry in directory(offset)? {
        let field = match u16::from_le_bytes([entry[0], entry[1]]) {
            0x9003 => &mut date,
            0x9291 => &mut sub,
            0x9011 => &mut zone,
            _ => continue,
        };
        if field.is_some() || entry[2..4] != [2, 0] { return None; }
        let length = u32::from_le_bytes(entry[4..8].try_into().ok()?) as usize;
        let value = if length <= 4 {
            &entry[8..8 + length]
        } else {
            let start = u32::from_le_bytes(entry[8..].try_into().ok()?) as usize;
            bytes.get(start..start.checked_add(length)?)?
        };
        if value.last() != Some(&0) || length > 32 { return None; }
        *field = Some(value);
    }
    if sub.is_some_and(|v| v.len() > 16) || zone.is_some_and(|v| v.len() > 16) { return None; }
    let original = stamp_from(date?, sub.unwrap_or_default(), zone.unwrap_or_default())?;
    Some(SourceClock { kind: FileKind::Raw, width: 0, height: 0, original: Some(original), digitized: None, tiff: None, modified })
}

pub(crate) fn read_mapped_clock(
    handle: windows_sys::Win32::Foundation::HANDLE, size: usize, kind: FileKind,
    extension: &str, modified: Option<FileInstant>,
) -> Option<SourceClock> {
    read_clock(kind, extension, modified, |code, ext, text| unsafe {
        pickpick_exif_read_file(handle, size, code, ext, text)
    })
}

fn read_clock(
    kind: FileKind, extension: &str, modified: Option<FileInstant>,
    read: impl FnOnce(i32, *const i8, &mut ExifText) -> i32,
) -> Option<SourceClock> {
    let mut clock = SourceClock {
        kind,
        width: 0,
        height: 0,
        original: None,
        digitized: None,
        tiff: None,
        modified,
    };
    let mut text = ExifText {
        original: [0; 32],
        original_sub: [0; 16],
        original_offset: [0; 16],
        digitized: [0; 32],
        digitized_sub: [0; 16],
        digitized_offset: [0; 16],
        tiff: [0; 32],
        tiff_sub: [0; 16],
        tiff_offset: [0; 16],
        width: 0,
        height: 0,
    };
    let extension = std::ffi::CString::new(extension.to_ascii_lowercase()).unwrap_or_else(|_| std::ffi::CString::new("").unwrap());
    let kind_code = match kind {
        FileKind::Jpeg => KIND_JPEG,
        FileKind::Raw => KIND_RAW,
        FileKind::Other => KIND_OTHER,
    };
    match read(kind_code, extension.as_ptr(), &mut text) {
        -1 => return None,
        0 => return Some(clock),
        _ => {}
    }
    clock.width = text.width;
    clock.height = text.height;
    clock.original = stamp_from(&text.original, &text.original_sub, &text.original_offset);
    clock.digitized = stamp_from(&text.digitized, &text.digitized_sub, &text.digitized_offset);
    clock.tiff = stamp_from(&text.tiff, &text.tiff_sub, &text.tiff_offset);
    Some(clock)
}

pub fn resolve_capture_time(files: &[SourceClock], zone: ImportZone) -> CaptureTime {
    let raws: Vec<&SourceClock> = files.iter().filter(|file| file.kind == FileKind::Raw).collect();
    let jpegs: Vec<&SourceClock> = files.iter().filter(|file| file.kind == FileKind::Jpeg).collect();
    let others: Vec<&SourceClock> = files.iter().filter(|file| file.kind == FileKind::Other).collect();
    if let Some(stamp) = first_stamp(&raws, |file| file.original) {
        return from_stamp(stamp, TimeSource::RawCapture);
    }
    if let Some(stamp) = first_stamp(&jpegs, |file| file.original) {
        return from_stamp(stamp, TimeSource::JpegCapture);
    }
    if let Some(stamp) = first_stamp(&others, |file| file.original) {
        return from_stamp(stamp, TimeSource::OtherMetadata);
    }
    for group in [&raws, &jpegs, &others] {
        if let Some(stamp) = first_stamp(group, |file| file.digitized) {
            return from_stamp(stamp, TimeSource::OtherMetadata);
        }
    }
    for group in [&raws, &jpegs, &others] {
        if let Some(stamp) = first_stamp(group, |file| file.tiff) {
            return from_stamp(stamp, TimeSource::OtherMetadata);
        }
    }
    for group in [&jpegs, &raws, &others] {
        if let Some(instant) = group.iter().find_map(|file| file.modified) {
            return from_modified(instant, zone);
        }
    }
    CaptureTime::missing()
}

fn first_stamp<'a>(files: &[&'a SourceClock], pick: impl Fn(&SourceClock) -> Option<WallStamp>) -> Option<WallStamp> {
    files.iter().find_map(|file| pick(file))
}

fn from_stamp(stamp: WallStamp, source: TimeSource) -> CaptureTime {
    CaptureTime {
        source,
        year: stamp.year,
        month: stamp.month,
        day: stamp.day,
        hour: stamp.hour,
        minute: stamp.minute,
        second: stamp.second,
        nanosecond: stamp.nanosecond,
        utc_offset_minutes: stamp.offset_minutes,
    }
}

fn from_modified(instant: FileInstant, zone: ImportZone) -> CaptureTime {
    let offset = zone.offset_at(instant);
    let wall = wall_from_unix(instant.seconds, offset);
    CaptureTime {
        source: TimeSource::FileModified,
        year: wall.0,
        month: wall.1,
        day: wall.2,
        hour: wall.3,
        minute: wall.4,
        second: wall.5,
        nanosecond: instant.nanoseconds,
        utc_offset_minutes: Some(offset),
    }
}

fn stamp_from(date: &[u8], subsecond: &[u8], offset: &[u8]) -> Option<WallStamp> {
    let parsed = parse_exif_date(&cstring(date))?;
    Some(WallStamp {
        year: parsed.0,
        month: parsed.1,
        day: parsed.2,
        hour: parsed.3,
        minute: parsed.4,
        second: parsed.5,
        nanosecond: nanoseconds(&cstring(subsecond)),
        offset_minutes: offset_minutes(&cstring(offset)),
    })
}

fn cstring(bytes: &[u8]) -> String {
    let end = bytes.iter().position(|byte| *byte == 0).unwrap_or(bytes.len());
    String::from_utf8_lossy(&bytes[..end]).into_owned()
}

fn parse_exif_date(text: &str) -> Option<(i32, i32, i32, i32, i32, i32)> {
    let mut bytes: Vec<u8> = text.as_bytes().to_vec();
    while matches!(bytes.last(), Some(0x20 | 0x00)) {
        bytes.pop();
    }
    if bytes.len() != 19 {
        return None;
    }
    let separators = [(4, b':'), (7, b':'), (10, b' '), (13, b':'), (16, b':')];
    let mut digits = Vec::with_capacity(14);
    for index in 0..19 {
        let byte = bytes[index];
        if let Some((_, expected)) = separators.iter().find(|(at, _)| *at == index) {
            if byte != *expected {
                return None;
            }
        } else if !(b'0'..=b'9').contains(&byte) {
            return None;
        } else {
            digits.push((byte - b'0') as i32);
        }
    }
    let year = digits[0] * 1000 + digits[1] * 100 + digits[2] * 10 + digits[3];
    let month = digits[4] * 10 + digits[5];
    let day = digits[6] * 10 + digits[7];
    let hour = digits[8] * 10 + digits[9];
    let minute = digits[10] * 10 + digits[11];
    let second = digits[12] * 10 + digits[13];
    if !is_valid_civil(year, month, day, hour, minute, second) {
        return None;
    }
    Some((year, month, day, hour, minute, second))
}

fn is_valid_civil(year: i32, month: i32, day: i32, hour: i32, minute: i32, second: i32) -> bool {
    if year < 1 || !(1..=12).contains(&month) || !(0..=23).contains(&hour) || !(0..=59).contains(&minute) || !(0..=59).contains(&second)
    {
        return false;
    }
    (1..=days_in_month(year, month)).contains(&day)
}

fn days_in_month(year: i32, month: i32) -> i32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 if is_leap(year) => 29,
        2 => 28,
        _ => 0,
    }
}

fn is_leap(year: i32) -> bool {
    year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

fn nanoseconds(text: &str) -> i32 {
    if text.is_empty() {
        return 0;
    }
    let mut value = 0i32;
    let mut digits = 0i32;
    for byte in text.as_bytes() {
        if !(b'0'..=b'9').contains(byte) {
            return 0;
        }
        if digits < 9 {
            value = value * 10 + i32::from(byte - b'0');
            digits += 1;
        }
    }
    let mut scale = 1i32;
    for _ in digits..9 {
        scale *= 10;
    }
    value * scale
}

fn offset_minutes(text: &str) -> Option<i32> {
    let bytes = text.as_bytes();
    if bytes.len() != 6 || (bytes[0] != b'+' && bytes[0] != b'-') || bytes[3] != b':' {
        return None;
    }
    let pair = |first: usize| -> Option<i32> {
        if !(b'0'..=b'9').contains(&bytes[first]) || !(b'0'..=b'9').contains(&bytes[first + 1]) {
            return None;
        }
        Some(i32::from(bytes[first] - b'0') * 10 + i32::from(bytes[first + 1] - b'0'))
    };
    let hour = pair(1)?;
    let minute = pair(4)?;
    if hour > 23 || minute > 59 {
        return None;
    }
    let total = hour * 60 + minute;
    Some(if bytes[0] == b'-' { -total } else { total })
}

pub fn filetime_to_instant(ticks: i64) -> Option<FileInstant> {
    const EPOCH_DIFF: i64 = 11_644_473_600_000_0000;
    if ticks < EPOCH_DIFF {
        return None;
    }
    let unix_100ns = ticks - EPOCH_DIFF;
    Some(FileInstant {
        seconds: unix_100ns / 10_000_000,
        nanoseconds: ((unix_100ns % 10_000_000) * 100) as i32,
    })
}

fn wall_from_unix(seconds: i64, offset_minutes: i32) -> (i32, i32, i32, i32, i32, i32) {
    let local = seconds + i64::from(offset_minutes) * 60;
    let days = local.div_euclid(86_400);
    let secs = local.rem_euclid(86_400) as i32;
    let (year, month, day) = civil_from_days(days);
    (year, month, day, secs / 3600, (secs % 3600) / 60, secs % 60)
}

fn civil_from_days(days_since_epoch: i64) -> (i32, i32, i32) {
    let z = days_since_epoch + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = (doy - (153 * mp + 2) / 5 + 1) as i32;
    let month = if mp < 10 { mp + 3 } else { mp - 9 } as i32;
    let year = (if month <= 2 { y + 1 } else { y }) as i32;
    (year, month, day)
}

#[cfg(test)]
pub(crate) fn jpeg_with_original(date: &str, subsecond: Option<&str>, offset: Option<&str>) -> Vec<u8> {
    wrap_jpeg(&tiff_container(Container::Jpeg, date, subsecond, offset, None, None))
}

#[cfg(test)]
pub(crate) fn raw_with_original(container: Container, date: &str) -> Vec<u8> {
    tiff_container(container, date, None, None, None, None)
}

#[cfg(test)]
#[derive(Clone, Copy)]
pub(crate) enum Container {
    Jpeg,
    Cr2,
    Rw2,
}

#[cfg(test)]
fn wrap_jpeg(tiff: &[u8]) -> Vec<u8> {
    let mut payload = b"Exif\0\0".to_vec();
    payload.extend_from_slice(tiff);
    let mut jpeg = vec![0xFF, 0xD8, 0xFF, 0xE1];
    let length = (payload.len() + 2) as u16;
    jpeg.extend_from_slice(&length.to_be_bytes());
    jpeg.extend_from_slice(&payload);
    jpeg.extend_from_slice(&[0xFF, 0xD9]);
    jpeg
}

#[cfg(test)]
struct BuiltEntry {
    tag: u16,
    kind: EntryKind,
}

#[cfg(test)]
enum EntryKind {
    Long(u32),
    Ascii(String),
    AsciiInline([u8; 4], u32),
    AsciiOffset(u32, u32),
}

#[cfg(test)]
fn tiff_container(
    container: Container,
    original: &str,
    subsecond: Option<&str>,
    offset: Option<&str>,
    digitized: Option<&str>,
    tiff_date: Option<&str>,
) -> Vec<u8> {
    let (header_len, magic) = match container {
        Container::Jpeg => (8usize, 42u16),
        Container::Cr2 => (16, 42),
        Container::Rw2 => (24, 0x55),
    };
    let mut exif = vec![BuiltEntry {
        tag: 0x9003,
        kind: EntryKind::Ascii(original.to_string()),
    }];
    if let Some(subsecond) = subsecond {
        exif.push(BuiltEntry {
            tag: 0x9291,
            kind: EntryKind::Ascii(subsecond.to_string()),
        });
    }
    if let Some(offset) = offset {
        exif.push(BuiltEntry {
            tag: 0x9011,
            kind: EntryKind::Ascii(offset.to_string()),
        });
    }
    if let Some(digitized) = digitized {
        exif.push(BuiltEntry {
            tag: 0x9004,
            kind: EntryKind::Ascii(digitized.to_string()),
        });
    }
    let mut ifd0 = Vec::new();
    if let Some(tiff_date) = tiff_date {
        ifd0.push(BuiltEntry {
            tag: 0x0132,
            kind: EntryKind::Ascii(tiff_date.to_string()),
        });
    }
    ifd0.push(BuiltEntry {
        tag: 0x8769,
        kind: EntryKind::Long(0),
    });
    encode_tiff(header_len, magic, &mut ifd0, &mut exif)
}

#[cfg(test)]
fn encode_tiff(header_len: usize, magic: u16, ifd0: &mut [BuiltEntry], exif: &mut [BuiltEntry]) -> Vec<u8> {
    let ifd0_bytes = 2 + ifd0.len() * 12 + 4;
    let exif_at = header_len + ifd0_bytes;
    let exif_bytes = 2 + exif.len() * 12 + 4;
    let mut strings_at = exif_at + exif_bytes;
    let mut blobs = Vec::new();
    place_strings(ifd0, &mut strings_at, &mut blobs);
    place_strings(exif, &mut strings_at, &mut blobs);
    if let Some(pointer) = ifd0.iter_mut().find(|entry| entry.tag == 0x8769) {
        pointer.kind = EntryKind::Long(exif_at as u32);
    }
    let mut out = vec![0u8; header_len];
    out[0] = b'I';
    out[1] = b'I';
    out[2] = magic as u8;
    out[3] = (magic >> 8) as u8;
    let ifd_at = header_len as u32;
    out[4..8].copy_from_slice(&ifd_at.to_le_bytes());
    if header_len == 16 {
        out[8..12].copy_from_slice(b"CR\x02\x00");
    }
    write_ifd(&mut out, ifd0, 0);
    write_ifd(&mut out, exif, 0);
    out.extend_from_slice(&blobs);
    out
}

#[cfg(test)]
fn place_strings(entries: &mut [BuiltEntry], cursor: &mut usize, blobs: &mut Vec<u8>) {
    for entry in entries {
        let EntryKind::Ascii(text) = &entry.kind else {
            continue;
        };
        let mut bytes = text.as_bytes().to_vec();
        if !bytes.ends_with(&[0]) {
            bytes.push(0);
        }
        let count = bytes.len() as u32;
        if bytes.len() <= 4 {
            let mut inline = [0u8; 4];
            inline[..bytes.len()].copy_from_slice(&bytes);
            entry.kind = EntryKind::AsciiInline(inline, count);
        } else {
            let offset = *cursor;
            *cursor += bytes.len();
            blobs.extend_from_slice(&bytes);
            entry.kind = EntryKind::AsciiOffset(offset as u32, count);
        }
    }
}

#[cfg(test)]
fn write_ifd(out: &mut Vec<u8>, entries: &[BuiltEntry], next: u32) {
    let start = out.len();
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    for entry in entries {
        out.extend_from_slice(&entry.tag.to_le_bytes());
        match &entry.kind {
            EntryKind::Long(value) => {
                out.extend_from_slice(&4u16.to_le_bytes());
                out.extend_from_slice(&1u32.to_le_bytes());
                out.extend_from_slice(&value.to_le_bytes());
            }
            EntryKind::Ascii(_) => panic!("ascii was not placed"),
            EntryKind::AsciiInline(bytes, count) => {
                out.extend_from_slice(&2u16.to_le_bytes());
                out.extend_from_slice(&count.to_le_bytes());
                out.extend_from_slice(bytes);
            }
            EntryKind::AsciiOffset(offset, count) => {
                out.extend_from_slice(&2u16.to_le_bytes());
                out.extend_from_slice(&count.to_le_bytes());
                out.extend_from_slice(&offset.to_le_bytes());
            }
        }
    }
    out.extend_from_slice(&next.to_le_bytes());
    let _ = start;
}

#[cfg(test)]
pub(crate) fn raw_with_preview_only(container: Container, preview_date: &str) -> Vec<u8> {
    let mut raw = tiff_container(container, "2024:06:18 10:00:05", None, None, None, None);
    // 主 IFD 里的时间留着。预览 JPEG 使用另一个时间，读主 IFD 时不能被它替换。
    raw.extend_from_slice(&jpeg_with_original(preview_date, None, None));
    raw
}

#[cfg(test)]
pub(crate) fn raw_without_main_time(container: Container, preview_date: &str) -> Vec<u8> {
    let (header_len, magic) = match container {
        Container::Jpeg => (8usize, 42u16),
        Container::Cr2 => (16, 42),
        Container::Rw2 => (24, 0x55),
    };
    let mut ifd0 = vec![BuiltEntry {
        tag: 0x010F,
        kind: EntryKind::Ascii("Pick".to_string()),
    }];
    let mut exif = Vec::new();
    let mut bytes = encode_tiff(header_len, magic, &mut ifd0, &mut exif);
    bytes.extend_from_slice(&jpeg_with_original(preview_date, None, None));
    bytes
}

#[cfg(test)]
mod tests {
    use super::*;

    fn clock(kind: FileKind, original: Option<WallStamp>, modified: Option<FileInstant>) -> SourceClock {
        SourceClock {
            kind,
            width: 0,
            height: 0,
            original,
            digitized: None,
            tiff: None,
            modified,
        }
    }

    fn stamp(day: i32, hour: i32, offset: Option<i32>) -> WallStamp {
        WallStamp {
            year: 2024,
            month: 6,
            day,
            hour,
            minute: 30,
            second: 0,
            nanosecond: 0,
            offset_minutes: offset,
        }
    }

    #[test]
    fn seven_levels_prefer_raw_original_and_keep_the_wall_date() {
        let zone = ImportZone::fixed(480);
        let raw = clock(FileKind::Raw, Some(stamp(18, 0, Some(-720))), None);
        let jpeg = clock(FileKind::Jpeg, Some(stamp(19, 8, Some(0))), Some(FileInstant { seconds: 0, nanoseconds: 0 }));
        let captured = resolve_capture_time(&[jpeg.clone(), raw], zone);
        assert_eq!(captured.source, TimeSource::RawCapture);
        assert_eq!(captured.day_key(), "2024-06-18");
        assert_eq!(captured.hour, 0);
        assert_eq!(captured.utc_offset_minutes, Some(-720));
        assert_ne!(captured.day_key(), "2024-06-17");

        let jpeg_only = resolve_capture_time(&[jpeg.clone()], zone);
        assert_eq!(jpeg_only.source, TimeSource::JpegCapture);
        assert_eq!(jpeg_only.day_key(), "2024-06-19");

        let other = clock(FileKind::Other, Some(stamp(20, 1, None)), None);
        let other_time = resolve_capture_time(&[other], zone);
        assert_eq!(other_time.source, TimeSource::OtherMetadata);
        assert_eq!(other_time.day_key(), "2024-06-20");
        assert!(other_time.utc_offset_minutes.is_none());

        let mut digitized = clock(FileKind::Raw, None, None);
        digitized.digitized = Some(stamp(21, 2, Some(60)));
        let mut jpeg_digitized = clock(FileKind::Jpeg, None, None);
        jpeg_digitized.digitized = Some(stamp(22, 3, Some(0)));
        let digitized_time = resolve_capture_time(&[jpeg_digitized, digitized], zone);
        assert_eq!(digitized_time.day_key(), "2024-06-21");
        assert_eq!(digitized_time.source, TimeSource::OtherMetadata);

        let mut tiff_raw = clock(FileKind::Raw, None, None);
        tiff_raw.tiff = Some(stamp(23, 4, None));
        let mut tiff_jpeg = clock(FileKind::Jpeg, None, Some(FileInstant { seconds: 1_700_000_000, nanoseconds: 5 }));
        tiff_jpeg.tiff = Some(stamp(24, 5, None));
        let tiff_time = resolve_capture_time(&[tiff_jpeg.clone(), tiff_raw], zone);
        assert_eq!(tiff_time.day_key(), "2024-06-23");

        let modified_only = clock(
            FileKind::Jpeg,
            None,
            Some(FileInstant {
                seconds: 1_700_000_000,
                nanoseconds: 5,
            }),
        );
        let modified = resolve_capture_time(&[modified_only], zone);
        assert_eq!(modified.source, TimeSource::FileModified);
        assert_eq!(modified.utc_offset_minutes, Some(480));
        assert!(!modified.day_key().is_empty());

        let raw_modified = clock(FileKind::Raw, None, Some(FileInstant { seconds: 0, nanoseconds: 9 }));
        let jpeg_modified = clock(FileKind::Jpeg, None, Some(FileInstant { seconds: 86_400, nanoseconds: 0 }));
        let paired = resolve_capture_time(&[raw_modified, jpeg_modified], ImportZone::fixed(0));
        assert_eq!(paired.source, TimeSource::FileModified);
        assert_eq!(paired.day_key(), "1970-01-02");

        assert_eq!(resolve_capture_time(&[], zone).source, TimeSource::Missing);
        assert_eq!(resolve_capture_time(&[], zone).day_key(), "");
    }

    #[test]
    fn exiv2_reads_main_ifd_and_drops_raw_preview_time() {
        let jpeg = jpeg_with_original("2024:06:18 10:00:05", Some("12"), Some("+08:00"));
        let jpeg_clock = read_source_clock(&jpeg, FileKind::Jpeg, "jpg", None);
        let original = jpeg_clock.original.expect("jpg original");
        assert_eq!((original.year, original.month, original.day), (2024, 6, 18));
        assert_eq!((original.hour, original.minute, original.second), (10, 0, 5));
        assert_eq!(original.nanosecond, 120_000_000);
        assert_eq!(original.offset_minutes, Some(480));
        let captured = resolve_capture_time(&[jpeg_clock], ImportZone::fixed(0));
        assert_eq!(captured.day_key(), "2024-06-18");
        assert_eq!(captured.source, TimeSource::JpegCapture);

        for (container, extension) in [(Container::Cr2, "cr2"), (Container::Rw2, "rw2")] {
            let with_preview = raw_with_preview_only(container, "1999:01:01 00:00:00");
            let raw_clock = read_source_clock(&with_preview, FileKind::Raw, extension, None);
            let raw_original = raw_clock.original.expect(extension);
            assert_eq!(raw_original.year, 2024, "{extension} borrowed the preview year");
            assert_eq!(raw_original.month, 6);
            let preview_only = raw_without_main_time(container, "1999:01:01 00:00:00");
            let ignored = read_source_clock(&preview_only, FileKind::Raw, extension, None);
            assert!(ignored.original.is_none(), "{extension} used the preview JPEG time");
            let paired_jpeg = read_source_clock(&jpeg, FileKind::Jpeg, "jpg", None);
            let resolved = resolve_capture_time(&[ignored, paired_jpeg], ImportZone::fixed(480));
            assert_eq!(resolved.source, TimeSource::JpegCapture);
            assert_eq!(resolved.day_key(), "2024-06-18");
        }

        assert!(parse_exif_date("2023:02:29 00:00:00").is_none());
        assert!(parse_exif_date("2024:02:29 00:00:00").is_some());
        assert_eq!(nanoseconds("1"), 100_000_000);
        assert_eq!(nanoseconds("1234567899"), 123_456_789);
        assert_eq!(nanoseconds("12a"), 0);
        assert_eq!(offset_minutes("-05:30"), Some(-330));
        assert!(offset_minutes("Z").is_none());
    }

    #[test]
    fn file_modified_uses_the_import_offset_once() {
        let utc = FileInstant {
            seconds: 1_718_676_000,
            nanoseconds: 250_000_000,
        };
        let east = from_modified(utc, ImportZone::fixed(480));
        assert_eq!(east.day_key(), "2024-06-18");
        assert_eq!((east.hour, east.minute, east.second), (10, 0, 0));
        assert_eq!(east.nanosecond, 250_000_000);
        let west = from_modified(utc, ImportZone::fixed(-180));
        assert_eq!(west.day_key(), "2024-06-17");
        assert_eq!(west.hour, 23);
        let zone = ImportZone::capture();
        assert!((-14 * 60..=14 * 60).contains(&zone.offset_minutes));
        assert!(!zone.format_id().is_empty());
    }
}

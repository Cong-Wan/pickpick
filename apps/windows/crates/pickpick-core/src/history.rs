// version: 1.0
// author: wilbur
// decription: 分析历史的索引、分组快照与选片进度的二进制编解码
#![allow(non_snake_case)]

use sha2::{Digest, Sha256};

use crate::ids::SessionId;
use crate::models::{
    DayGrouping, GroupingSnapshot, GroupingSource, PairDiagnostic, PairSummary, PhotoAnalysisSummary,
    PhotoFailure, PhotoQuality, SelectionSnapshotProvenance, SnapshotGroup, SourceKind,
};
use crate::review::{Disposition, GroupKind, GroupReviewState, PhotoReviewState, ReviewChange, ReviewGroup, ReviewStep};

const FORMAT_VERSION: u32 = 1;
const HEADER_BYTES: usize = 48;
const MAX_TEXT_BYTES: usize = 64 * 1024;
const MAX_ITEMS: usize = 1_000_000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HistoryEntry {
    pub libraryId: String,
    pub displayPath: String,
    pub name: String,
    pub photoCount: u32,
    pub savedLabel: String,
}

pub struct HistorySnapshotRecord {
    pub manifestFingerprint: String,
    pub analysisFingerprint: String,
    pub savedLabel: String,
    pub snapshot: GroupingSnapshot,
}

pub struct HistoryPhotoProgress {
    pub photoId: String,
    pub contentVersions: Vec<u64>,
    pub state: PhotoReviewState,
}

pub struct HistoryProgressRecord {
    pub libraryId: String,
    pub volumeSerial: u64,
    pub directoryId: u128,
    pub manifestFingerprint: String,
    pub selectedDay: Option<String>,
    pub favoritesOnly: bool,
    pub viewerPhotoId: Option<String>,
    pub photos: Vec<HistoryPhotoProgress>,
    pub groups: Vec<(ReviewGroup, GroupReviewState)>,
}

type HistoryResult<T> = Result<T, &'static str>;

struct Writer {
    bytes: Vec<u8>,
    limit: usize,
}

impl Writer {
    fn append(&mut self, bytes: &[u8]) -> HistoryResult<()> {
        if self.bytes.len().saturating_add(bytes.len()) > self.limit {
            return Err("分析历史超过文件大小上限");
        }
        self.bytes.extend_from_slice(bytes);
        Ok(())
    }
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, len: usize) -> HistoryResult<&'a [u8]> {
        let (value, rest) = self.0.split_at_checked(len).ok_or("分析历史文件不完整")?;
        self.0 = rest;
        Ok(value)
    }
}

trait Field: Sized {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()>;
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self>;
}

macro_rules! number {
    ($($ty:ty),+) => { $(
        impl Field for $ty {
            fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
                out.append(&self.to_le_bytes())
            }
            fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
                let bytes = input.take(std::mem::size_of::<Self>())?;
                Ok(Self::from_le_bytes(bytes.try_into().map_err(|_| "分析历史数字长度无效")?))
            }
        }
    )+ };
}
number!(u8, u32, i32, u64, u128, f64);

macro_rules! variants {
    ($ty:ty, $($tag:literal => $variant:path),+) => {
        impl Field for $ty {
            fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
                let tag: u8 = match self { $($variant => $tag),+ };
                tag.encode(out)
            }
            fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
                match u8::decode(input)? {
                    $($tag => Ok($variant),)+
                    _ => Err("分析历史枚举值无效"),
                }
            }
        }
    };
}
variants!(GroupingSource, 0 => GroupingSource::DateOnly, 1 => GroupingSource::Sample, 2 => GroupingSource::Similarity);
variants!(GroupKind, 0 => GroupKind::Normal, 1 => GroupKind::Similar);
variants!(SourceKind, 0 => SourceKind::Jpeg, 1 => SourceKind::RawPreview, 2 => SourceKind::RawDecode);
variants!(Disposition, 0 => Disposition::Pending, 1 => Disposition::Kept, 2 => Disposition::Deleted);

impl Field for bool {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()> { u8::from(*self).encode(out) }
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
        match u8::decode(input)? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err("分析历史标志位无效"),
        }
    }
}

impl Field for SessionId {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()> { self.0.encode(out) }
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> { u128::decode(input).map(Self) }
}

impl Field for String {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
        if self.len() > MAX_TEXT_BYTES { return Err("分析历史文本过长"); }
        (self.len() as u32).encode(out)?;
        out.append(self.as_bytes())
    }
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
        let len = u32::decode(input)? as usize;
        if len > MAX_TEXT_BYTES { return Err("分析历史文本过长"); }
        String::from_utf8(input.take(len)?.to_vec()).map_err(|_| "分析历史文本编码无效")
    }
}

impl<T: Field> Field for Option<T> {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
        self.is_some().encode(out)?;
        if let Some(value) = self { value.encode(out)?; }
        Ok(())
    }
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
        bool::decode(input)?.then(|| T::decode(input)).transpose()
    }
}

impl<T: Field> Field for Vec<T> {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
        if self.len() > MAX_ITEMS { return Err("分析历史条目过多"); }
        (self.len() as u32).encode(out)?;
        for value in self { value.encode(out)?; }
        Ok(())
    }
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
        let count = u32::decode(input)? as usize;
        if count > MAX_ITEMS || count > input.0.len() { return Err("分析历史条目数无效"); }
        let mut values = Vec::new();
        for _ in 0..count { values.push(T::decode(input)?); }
        Ok(values)
    }
}

impl Field for (ReviewGroup, GroupReviewState) {
    fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
        self.0.encode(out)?;
        self.1.encode(out)
    }
    fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
        Ok((ReviewGroup::decode(input)?, GroupReviewState::decode(input)?))
    }
}

// 读写使用同一份字段顺序，改动持久化字段时同步递增 FORMAT_VERSION。
macro_rules! fields {
    ($ty:ty, $($field:ident),+ $(,)?) => {
        impl Field for $ty {
            fn encode(&self, out: &mut Writer) -> HistoryResult<()> {
                $(self.$field.encode(out)?;)+
                Ok(())
            }
            fn decode(input: &mut Reader<'_>) -> HistoryResult<Self> {
                Ok(Self { $($field: Field::decode(input)?),+ })
            }
        }
    };
}
fields!(HistoryEntry, libraryId, displayPath, name, photoCount, savedLabel);
fields!(HistorySnapshotRecord, manifestFingerprint, analysisFingerprint, savedLabel, snapshot);
fields!(HistoryPhotoProgress, photoId, contentVersions, state);
fields!(HistoryProgressRecord, libraryId, volumeSerial, directoryId, manifestFingerprint, selectedDay,
    favoritesOnly, viewerPhotoId, photos, groups);
fields!(GroupingSnapshot, request_id, library_id, manifest_revision, source, days, algorithm_version,
    feature_fingerprint, evidence_fingerprint, config_fingerprint, selection_provenance);
fields!(SelectionSnapshotProvenance, analysis_request_id, analysis_manifest_revision, filtered, requires_review);
fields!(DayGrouping, day_key, ordered_ids, normal_group, similar_groups, time_fallback_count, failures,
    photo_summaries, pair_summary);
fields!(SnapshotGroup, group_id, kind, member_ids, min_pair_score, min_pair_first, min_pair_second);
fields!(PhotoFailure, photo_id, reason);
fields!(PhotoAnalysisSummary, photo_id, analyzed, used_source, source_width, source_height, keypoints,
    weak_keypoints, quality);
fields!(PhotoQuality, exposure_good, median_luma, active_cells, sharpness);
fields!(PairSummary, total_pairs, source_unavailable_count, compute_failed_count, diagnostics,
    compared_pairs, skipped_pairs);
fields!(PairDiagnostic, first, second, reason, details);
fields!(PhotoReviewState, disposition, liked, like_revision, rotation);
fields!(ReviewGroup, id, kind, member_ids);
fields!(GroupReviewState, template_photo_id, rotation, history);
fields!(ReviewStep, changes, previous_template_id, auto_kept);
fields!(ReviewChange, photo_id, previous);

pub trait HistoryFile: Sized {
    const LIMIT: usize;
    fn toBytes(&self) -> HistoryResult<Vec<u8>>;
    fn fromBytes(bytes: &[u8]) -> HistoryResult<Self>;
}

macro_rules! historyFile {
    ($ty:ty, $magic:literal, $limit:expr) => {
        impl HistoryFile for $ty {
            const LIMIT: usize = $limit;
            fn toBytes(&self) -> HistoryResult<Vec<u8>> {
                let mut out = Writer { bytes: vec![0; HEADER_BYTES], limit: Self::LIMIT };
                self.encode(&mut out)?;
                let (header, payload) = out.bytes.split_at_mut(HEADER_BYTES);
                header[..4].copy_from_slice($magic);
                header[4..8].copy_from_slice(&FORMAT_VERSION.to_le_bytes());
                header[8..16].copy_from_slice(&(payload.len() as u64).to_le_bytes());
                header[16..].copy_from_slice(&Sha256::digest(payload));
                Ok(out.bytes)
            }
            fn fromBytes(bytes: &[u8]) -> HistoryResult<Self> {
                if bytes.len() > Self::LIMIT { return Err("分析历史文件过大"); }
                let (header, payload) = bytes.split_at_checked(HEADER_BYTES).ok_or("分析历史文件过短")?;
                if &header[..4] != $magic || header[4..8] != FORMAT_VERSION.to_le_bytes() {
                    return Err("分析历史格式不兼容");
                }
                if header[8..16] != (payload.len() as u64).to_le_bytes() || &header[16..] != Sha256::digest(payload).as_slice() {
                    return Err("分析历史文件校验失败");
                }
                let mut input = Reader(payload);
                let value = Self::decode(&mut input)?;
                if !input.0.is_empty() { return Err("分析历史文件尾部有多余字节"); }
                Ok(value)
            }
        }
    };
}

historyFile!(Vec<HistoryEntry>, b"PKHI", 2 << 20);
historyFile!(HistorySnapshotRecord, b"PKHS", 128 << 20);
historyFile!(HistoryProgressRecord, b"PKHP", 64 << 20);

// version: 1.0
// author: wilbur
// decription: 拍摄日期分区与示例预置场景

//! 对齐 `photoDayPartition` 和 `sampleGroupingProvider.presetDays`。
//! 日期键按 UTF-8 降序，未知日期放最后。日内先比墙上秒减偏移，再比纳秒，再比照片 ID。

use std::collections::BTreeMap;

use crate::models::{CaptureTime, PhotoAsset, TimeSource};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DayBatch {
    pub day_key: String,
    pub photos: Vec<PhotoAsset>,
    pub time_fallback_count: i32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PresetDay {
    pub day_key: String,
    pub ordered_ids: Vec<String>,
    pub normal_ids: Vec<String>,
    pub similar_members: Vec<Vec<String>>,
    pub time_fallback_count: i32,
}

pub fn partition_day_key(captured: &CaptureTime) -> String {
    if captured.source == TimeSource::Missing || captured.year <= 0 || captured.month <= 0 || captured.day <= 0 {
        String::new()
    } else {
        captured.day_key()
    }
}

pub fn photo_precedes(left: &PhotoAsset, right: &PhotoAsset) -> bool {
    let left_seconds = left.captured.seconds_within_day();
    let right_seconds = right.captured.seconds_within_day();
    if left_seconds != right_seconds {
        return left_seconds < right_seconds;
    }
    if left.captured.nanosecond != right.captured.nanosecond {
        return left.captured.nanosecond < right.captured.nanosecond;
    }
    left.id.as_bytes() < right.id.as_bytes()
}

pub fn partition_batches(photos: &[PhotoAsset]) -> Result<Vec<DayBatch>, String> {
    let mut seen = BTreeMap::<&str, ()>::new();
    for photo in photos {
        if photo.id.is_empty() {
            return Err("清单存在空的照片 ID".to_string());
        }
        if seen.insert(photo.id.as_str(), ()).is_some() {
            return Err(format!("清单存在重复的照片 ID：{}", photo.id));
        }
    }
    let mut dated: BTreeMap<String, Vec<PhotoAsset>> = BTreeMap::new();
    let mut undated = Vec::new();
    for photo in photos {
        let key = partition_day_key(&photo.captured);
        if key.is_empty() {
            undated.push(photo.clone());
        } else {
            dated.entry(key).or_default().push(photo.clone());
        }
    }
    let mut result = Vec::new();
    let mut keys: Vec<String> = dated.keys().cloned().collect();
    keys.sort_by(|left, right| right.cmp(left));
    for key in keys {
        let photos = dated.remove(&key).unwrap_or_default();
        result.push(make_batch(key, photos));
    }
    if !undated.is_empty() {
        result.push(make_batch(String::new(), undated));
    }
    Ok(result)
}

fn make_batch(day_key: String, mut photos: Vec<PhotoAsset>) -> DayBatch {
    if day_key.is_empty() {
        photos.sort_by(|left, right| left.id.as_bytes().cmp(right.id.as_bytes()));
    } else {
        photos.sort_by(|left, right| {
            if photo_precedes(left, right) {
                std::cmp::Ordering::Less
            } else if photo_precedes(right, left) {
                std::cmp::Ordering::Greater
            } else {
                std::cmp::Ordering::Equal
            }
        });
    }
    let time_fallback_count = photos
        .iter()
        .filter(|photo| photo.captured.source == TimeSource::FileModified)
        .count() as i32;
    DayBatch {
        day_key,
        photos,
        time_fallback_count,
    }
}

pub fn preset_days(photos: &[PhotoAsset]) -> Result<Vec<PresetDay>, String> {
    let mut result = Vec::new();
    for batch in partition_batches(photos)? {
        let mut ordered_ids = Vec::new();
        let mut normal_ids = Vec::new();
        let mut similar_members = Vec::new();
        let mut current: Vec<String> = Vec::new();
        let mut current_scene: Option<String> = None;
        let mut last_frame = -1;
        let close_run = |current: &mut Vec<String>,
                         current_scene: &mut Option<String>,
                         last_frame: &mut i32,
                         normal_ids: &mut Vec<String>,
                         similar_members: &mut Vec<Vec<String>>| {
            if current.is_empty() {
                return;
            }
            if current.len() == 1 {
                normal_ids.append(current);
            } else {
                similar_members.push(std::mem::take(current));
            }
            *current_scene = None;
            *last_frame = -1;
        };
        for photo in &batch.photos {
            let Some(frame) = &photo.sample else {
                return Err(format!("示例照片缺少场景帧：{}", photo.display_name));
            };
            if current_scene.as_deref() != Some(frame.scene.as_str()) {
                close_run(
                    &mut current,
                    &mut current_scene,
                    &mut last_frame,
                    &mut normal_ids,
                    &mut similar_members,
                );
                current_scene = Some(frame.scene.clone());
            } else if frame.frame <= last_frame {
                return Err(format!("示例场景帧号未递增：{}", photo.display_name));
            }
            last_frame = frame.frame;
            current.push(photo.id.clone());
            ordered_ids.push(photo.id.clone());
        }
        close_run(
            &mut current,
            &mut current_scene,
            &mut last_frame,
            &mut normal_ids,
            &mut similar_members,
        );
        result.push(PresetDay {
            day_key: batch.day_key,
            ordered_ids,
            normal_ids,
            similar_members,
            time_fallback_count: batch.time_fallback_count,
        });
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::models::SampleFrame;

    fn photo(id: &str, hour: i32, second: i32, source: TimeSource, scene: Option<(&str, i32)>) -> PhotoAsset {
        PhotoAsset {
            id: id.to_string(),
            library_id: "lib".to_string(),
            display_name: id.to_string(),
            files: Vec::new(),
            captured: CaptureTime {
                source,
                year: if source == TimeSource::Missing { 0 } else { 2024 },
                month: if source == TimeSource::Missing { 0 } else { 6 },
                day: if source == TimeSource::Missing { 0 } else { 18 },
                hour,
                minute: 0,
                second,
                nanosecond: 0,
                utc_offset_minutes: Some(0),
            },
            sample: scene.map(|(name, frame)| SampleFrame {
                scene: name.to_string(),
                frame,
                path: format!("{name}-{frame}"),
            }),
        }
    }

    #[test]
    fn newer_day_comes_first_and_undated_sorts_by_id() {
        let mut later = photo("b", 1, 0, TimeSource::JpegCapture, None);
        later.captured.day = 19;
        let earlier = photo("a", 23, 0, TimeSource::FileModified, None);
        let missing_b = photo("m-b", 0, 0, TimeSource::Missing, None);
        let missing_a = photo("m-a", 0, 0, TimeSource::Missing, None);
        let batches = partition_batches(&[missing_b, earlier.clone(), later.clone(), missing_a]).unwrap();
        assert_eq!(batches[0].day_key, "2024-06-19");
        assert_eq!(batches[0].photos[0].id, "b");
        assert_eq!(batches[1].day_key, "2024-06-18");
        assert_eq!(batches[1].time_fallback_count, 1);
        assert_eq!(batches[2].day_key, "");
        assert_eq!(batches[2].photos[0].id, "m-a");
        assert_eq!(batches[2].photos[1].id, "m-b");
        let same_day_early = photo("a", 1, 0, TimeSource::JpegCapture, None);
        let same_day_late = photo("b", 1, 2, TimeSource::JpegCapture, None);
        assert!(photo_precedes(&same_day_early, &same_day_late));
        assert!(!photo_precedes(&same_day_late, &same_day_early));
    }

    #[test]
    fn preset_splits_scene_runs() {
        let photos = vec![
            photo("p1", 1, 0, TimeSource::JpegCapture, Some(("gate", 1))),
            photo("p2", 1, 1, TimeSource::JpegCapture, Some(("gate", 2))),
            photo("p3", 1, 2, TimeSource::JpegCapture, Some(("path", 1))),
        ];
        let days = preset_days(&photos).unwrap();
        assert_eq!(days[0].similar_members, vec![vec!["p1".to_string(), "p2".to_string()]]);
        assert_eq!(days[0].normal_ids, vec!["p3".to_string()]);
        let mut repeated = photos;
        repeated[1].sample.as_mut().unwrap().frame = 1;
        let error = preset_days(&repeated).unwrap_err();
        assert!(error.contains("帧号未递增"), "{error}");
    }
}

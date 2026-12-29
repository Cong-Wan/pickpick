// version: 1.0
// author: wilbur
// decription: 三套示例图库与预置分组

//! 场景、张数和起始编号对齐 `sampleLibraryLoader`。
//! 分组走 `preset_days`，不调用分析 C ABI，也不移动文件。

use pickpick_core::{
    library_id, photo_id, preset_days, stable_group_id, AcceptedLibrary, CaptureTime, DayGrouping, GroupKind,
    GroupingRequest, GroupingSnapshot, GroupingSource, LibraryManifest, PhotoAsset, SampleFrame, SessionId,
    SnapshotGroup, TimeSource,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SampleAlbum {
    pub id: &'static str,
    pub name: &'static str,
    pub cover: &'static str,
    pub count: usize,
    pub days: usize,
}

struct SceneDef {
    time: &'static str,
    name: &'static str,
    count: i32,
}

struct DayDef {
    date: &'static str,
    scenes: &'static [SceneDef],
}

struct LibraryDef {
    id: &'static str,
    name: &'static str,
    cover: &'static str,
    start: i32,
    days: &'static [DayDef],
}

const ALPINE: &[DayDef] = &[
    DayDef {
        date: "2026-06-18",
        scenes: &[
            SceneDef { time: "06:14", name: "alpineLake", count: 4 },
            SceneDef { time: "07:20", name: "hiker", count: 1 },
            SceneDef { time: "09:12", name: "boat", count: 2 },
            SceneDef { time: "16:47", name: "forest", count: 1 },
            SceneDef { time: "19:25", name: "sunset", count: 1 },
        ],
    },
    DayDef {
        date: "2026-06-17",
        scenes: &[
            SceneDef { time: "05:41", name: "peak", count: 3 },
            SceneDef { time: "10:15", name: "pier", count: 1 },
            SceneDef { time: "17:34", name: "ridge", count: 2 },
            SceneDef { time: "22:08", name: "night", count: 1 },
        ],
    },
    DayDef {
        date: "2026-06-16",
        scenes: &[
            SceneDef { time: "09:10", name: "valley", count: 1 },
            SceneDef { time: "14:32", name: "mountain", count: 2 },
        ],
    },
];

const TOKYO: &[DayDef] = &[
    DayDef {
        date: "2026-04-26",
        scenes: &[
            SceneDef { time: "15:43", name: "station", count: 1 },
            SceneDef { time: "17:10", name: "tower", count: 3 },
            SceneDef { time: "19:02", name: "street", count: 2 },
            SceneDef { time: "21:15", name: "alley", count: 1 },
        ],
    },
    DayDef {
        date: "2026-04-25",
        scenes: &[
            SceneDef { time: "16:36", name: "skyline", count: 1 },
            SceneDef { time: "19:15", name: "lantern", count: 2 },
            SceneDef { time: "20:23", name: "neon", count: 1 },
        ],
    },
];

const COAST: &[DayDef] = &[
    DayDef {
        date: "2026-02-12",
        scenes: &[
            SceneDef { time: "06:20", name: "beach", count: 1 },
            SceneDef { time: "07:40", name: "birds", count: 3 },
            SceneDef { time: "10:13", name: "surfer", count: 4 },
            SceneDef { time: "17:05", name: "foam", count: 1 },
        ],
    },
    DayDef {
        date: "2026-02-11",
        scenes: &[
            SceneDef { time: "13:03", name: "horizon", count: 1 },
            SceneDef { time: "18:42", name: "dusk", count: 1 },
        ],
    },
];

const LIBRARIES: &[LibraryDef] = &[
    LibraryDef { id: "alpineTrip", name: "山野之行", cover: "alpineLake", start: 4128, days: ALPINE },
    LibraryDef { id: "tokyoStreet", name: "东京街头", cover: "alley", start: 2670, days: TOKYO },
    LibraryDef { id: "coastWalk", name: "海岸漫游", cover: "surfer", start: 1516, days: COAST },
];

pub fn albums() -> Vec<SampleAlbum> {
    LIBRARIES
        .iter()
        .map(|definition| SampleAlbum {
            id: definition.id,
            name: definition.name,
            cover: definition.cover,
            count: photo_count(definition),
            days: definition.days.len(),
        })
        .collect()
}

pub fn load_sample(id: &str) -> Result<LibraryManifest, String> {
    let definition = LIBRARIES
        .iter()
        .find(|item| item.id == id)
        .ok_or_else(|| format!("未找到示例图库：{id}"))?;
    Ok(manifest(definition))
}

pub fn preset_snapshot(
    manifest: &LibraryManifest,
    request_id: SessionId,
    revision: SessionId,
) -> Result<GroupingSnapshot, String> {
    let presets = preset_days(&manifest.photos)?;
    let mut days = Vec::new();
    for preset in presets {
        let normal = if preset.normal_ids.is_empty() {
            None
        } else {
            Some(snapshot_group(
                GroupKind::Normal,
                &manifest.library_id,
                &preset.day_key,
                preset.normal_ids,
            ))
        };
        let similar = preset
            .similar_members
            .into_iter()
            .map(|members| snapshot_group(GroupKind::Similar, &manifest.library_id, &preset.day_key, members))
            .collect();
        days.push(DayGrouping {
            day_key: preset.day_key,
            ordered_ids: preset.ordered_ids,
            normal_group: normal,
            similar_groups: similar,
            time_fallback_count: preset.time_fallback_count,
            failures: Vec::new(),
            photo_summaries: None,
            pair_summary: None,
        });
    }
    Ok(GroupingSnapshot {
        request_id,
        library_id: manifest.library_id.clone(),
        manifest_revision: revision,
        source: GroupingSource::Sample,
        days,
        algorithm_version: None,
        feature_fingerprint: None,
        evidence_fingerprint: None,
        config_fingerprint: None,
        selection_provenance: None,
    })
}

pub fn request_for(manifest: &LibraryManifest, request_id: SessionId, revision: SessionId) -> GroupingRequest {
    GroupingRequest {
        request_id,
        library_id: manifest.library_id.clone(),
        manifest_revision: revision,
        root: manifest.root.clone(),
        photos: manifest.photos.clone(),
    }
}

pub fn accepted(manifest: &LibraryManifest, revision: SessionId) -> AcceptedLibrary {
    AcceptedLibrary {
        manifest: manifest.clone(),
        revision,
    }
}

fn snapshot_group(kind: GroupKind, library: &str, day_key: &str, member_ids: Vec<String>) -> SnapshotGroup {
    SnapshotGroup {
        group_id: stable_group_id(kind, library, day_key, &member_ids),
        kind,
        member_ids,
        min_pair_score: None,
        min_pair_first: None,
        min_pair_second: None,
    }
}

fn manifest(definition: &LibraryDef) -> LibraryManifest {
    let library = library_id(&format!("sampleLibrary\\{}", definition.id));
    let mut photos = Vec::new();
    let mut number = definition.start;
    for day in definition.days.iter().rev() {
        let (year, month, day_of_month) = parse_date(day.date);
        for scene in day.scenes {
            let (hour, minute) = parse_clock(scene.time);
            for frame in 0..scene.count {
                let display_name = format!("DSC_{number}.JPG");
                number += 1;
                let id = photo_id(library.as_str(), &[format!("{}\\{display_name}", scene.name)]);
                photos.push(PhotoAsset {
                    id,
                    library_id: library.clone(),
                    display_name,
                    files: Vec::new(),
                    captured: CaptureTime {
                        source: TimeSource::OtherMetadata,
                        year,
                        month,
                        day: day_of_month,
                        hour,
                        minute,
                        second: frame,
                        nanosecond: 0,
                        utc_offset_minutes: None,
                    },
                    sample: Some(SampleFrame {
                        scene: scene.name.to_string(),
                        frame,
                        path: format!("samples/{}.webp", scene.name),
                    }),
                });
            }
        }
    }
    photos.reverse();
    LibraryManifest {
        library_id: library,
        name: definition.name.to_string(),
        root: None,
        sample_id: Some(definition.id.to_string()),
        time_zone_id: "+00:00".to_string(),
        photos,
        warnings: Vec::new(),
    }
}

fn photo_count(definition: &LibraryDef) -> usize {
    definition
        .days
        .iter()
        .map(|day| day.scenes.iter().map(|scene| scene.count as usize).sum::<usize>())
        .sum()
}

fn parse_date(value: &str) -> (i32, i32, i32) {
    let mut parts = value.split('-');
    let year = parts.next().unwrap_or("0").parse().unwrap_or(0);
    let month = parts.next().unwrap_or("0").parse().unwrap_or(0);
    let day = parts.next().unwrap_or("0").parse().unwrap_or(0);
    (year, month, day)
}

fn parse_clock(value: &str) -> (i32, i32) {
    let mut parts = value.split(':');
    let hour = parts.next().unwrap_or("0").parse().unwrap_or(0);
    let minute = parts.next().unwrap_or("0").parse().unwrap_or(0);
    (hour, minute)
}

#[cfg(test)]
mod tests {
    use super::*;
    use pickpick_core::publish_if_valid;

    #[test]
    fn three_samples_publish_preset_groups_without_fingerprints() {
        let names: Vec<&str> = albums().iter().map(|album| album.name).collect();
        assert_eq!(names, vec!["山野之行", "东京街头", "海岸漫游"]);
        let manifest = load_sample("alpineTrip").unwrap();
        assert_eq!(manifest.photos.len(), 19);
        assert!(manifest.sample_id.is_some());
        let lake = manifest
            .photos
            .iter()
            .find(|photo| photo.display_name == "DSC_4138.JPG")
            .unwrap();
        assert_eq!(lake.sample.as_ref().unwrap().scene, "alpineLake");
        let revision = SessionId(3);
        let request_id = SessionId(4);
        let snapshot = preset_snapshot(&manifest, request_id, revision).unwrap();
        assert_eq!(snapshot.source, GroupingSource::Sample);
        assert!(snapshot.feature_fingerprint.is_none());
        let mut current = snapshot.clone();
        publish_if_valid(
            &mut current,
            snapshot,
            &request_for(&manifest, request_id, revision),
            &accepted(&manifest, revision),
            GroupingSource::Sample,
        )
        .unwrap();
        let june = current.days.iter().find(|day| day.day_key == "2026-06-18").unwrap();
        let similar = &june.similar_groups[0];
        assert_eq!(similar.member_ids.len(), 4);
        assert!(similar.member_ids.iter().any(|id| id == &lake.id));
    }
}

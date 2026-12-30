// version: 1.0
// author: wilbur
// decription: 顶层文件名配对

//! 顶层文件名配对。只看扩展名和主文件名，不调用系统枚举。
//!
//! 扩展名按 ASCII 大小写折叠。配对键也折叠主文件名：`Rose.JPG` 与 `rose.RW2` 是一张。
//! 这是方案 6.1 的 Windows 规则。Mac `folderScanner` 的配对键区分大小写，这里不沿用。

use std::collections::HashMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileClass {
    Jpeg,
    Raw,
    Other,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LogicalPhoto {
    pub display_name: String,
    pub file_names: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairWarning {
    pub stem: String,
    pub jpeg_count: usize,
    pub raw_count: usize,
    pub message: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairResult {
    pub photos: Vec<LogicalPhoto>,
    pub warnings: Vec<PairWarning>,
}

struct Item {
    original: String,
    stem: String,
    class: FileClass,
}

pub fn pair_file_names<S: AsRef<str>>(names: &[S]) -> PairResult {
    let mut groups: Vec<(String, Vec<Item>)> = Vec::new();
    let mut index: HashMap<String, usize> = HashMap::new();
    for name in names {
        let Some(item) = classify_name(name.as_ref()) else {
            continue;
        };
        if let Some(&slot) = index.get(&item.stem) {
            groups[slot].1.push(item);
        } else {
            index.insert(item.stem.clone(), groups.len());
            groups.push((item.stem.clone(), vec![item]));
        }
    }

    let mut photos = Vec::new();
    let mut warnings = Vec::new();
    for (stem, files) in groups {
        let jpegs: Vec<&Item> = files.iter().filter(|item| item.class == FileClass::Jpeg).collect();
        let raws: Vec<&Item> = files.iter().filter(|item| item.class == FileClass::Raw).collect();
        let others: Vec<&Item> = files.iter().filter(|item| item.class == FileClass::Other).collect();
        if jpegs.len() == 1 && raws.len() == 1 {
            photos.push(paired(jpegs[0], raws[0]));
            for other in others {
                photos.push(single(other));
            }
            continue;
        }
        if jpegs.len() > 1 || raws.len() > 1 {
            let mut listed: Vec<&str> = files.iter().map(|item| item.original.as_str()).collect();
            listed.sort();
            let names = listed.join("、");
            warnings.push(PairWarning {
                stem: stem.clone(),
                jpeg_count: jpegs.len(),
                raw_count: raws.len(),
                message: format!(
                    "同一文件名有 {} 张 JPG/JPEG 和 {} 张 RAW，无法配对，各自独立成片（{names}）",
                    jpegs.len(),
                    raws.len()
                ),
            });
        }
        for file in &files {
            photos.push(single(file));
        }
    }

    photos.sort_by(|left, right| {
        left.display_name
            .to_ascii_lowercase()
            .cmp(&right.display_name.to_ascii_lowercase())
            .then_with(|| left.display_name.cmp(&right.display_name))
            .then_with(|| left.file_names.cmp(&right.file_names))
    });
    warnings.sort_by(|left, right| left.stem.cmp(&right.stem).then_with(|| left.message.cmp(&right.message)));
    PairResult { photos, warnings }
}

fn paired(jpeg: &Item, raw: &Item) -> LogicalPhoto {
    let mut file_names = vec![jpeg.original.clone(), raw.original.clone()];
    file_names.sort_by(|left, right| {
        left.to_ascii_lowercase()
            .cmp(&right.to_ascii_lowercase())
            .then_with(|| left.cmp(right))
    });
    LogicalPhoto {
        display_name: jpeg.original.clone(),
        file_names,
    }
}

fn single(item: &Item) -> LogicalPhoto {
    LogicalPhoto {
        display_name: item.original.clone(),
        file_names: vec![item.original.clone()],
    }
}

pub fn file_class(name: &str) -> Option<FileClass> {
    split_name(name).map(|(_, _, class)| class)
}

fn classify_name(name: &str) -> Option<Item> {
    let (file_name, stem, class) = split_name(name)?;
    Some(Item {
        original: file_name.to_string(),
        stem: stem.to_ascii_lowercase(),
        class,
    })
}

fn split_name(name: &str) -> Option<(&str, &str, FileClass)> {
    let file_name = name.rsplit(['/', '\\']).next().unwrap_or(name);
    if file_name.is_empty() || file_name.starts_with('.') {
        return None;
    }
    let (stem, extension) = file_name.rsplit_once('.')?;
    if stem.is_empty() {
        return None;
    }
    let class = classify_extension(&extension.to_ascii_lowercase())?;
    Some((file_name, stem, class))
}

fn classify_extension(extension: &str) -> Option<FileClass> {
    match extension {
        "jpg" | "jpeg" => Some(FileClass::Jpeg),
        "cr2" | "rw2" => Some(FileClass::Raw),
        "png" | "webp" | "avif" | "heic" | "heif" => Some(FileClass::Other),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folds_case_when_pairing_jpeg_and_raw() {
        let upper = pair_file_names(&["IMG.JPG", "img.RW2"]);
        let swapped = pair_file_names(&["img.RW2", "IMG.JPG"]);
        assert_eq!(upper, swapped);
        assert!(upper.warnings.is_empty());
        assert_eq!(upper.photos.len(), 1);
        assert_eq!(upper.photos[0].display_name, "IMG.JPG");
        assert_eq!(
            upper.photos[0].file_names,
            vec!["IMG.JPG".to_string(), "img.RW2".to_string()]
        );

        let rose = pair_file_names(&["Rose.JPG", "rose.RW2"]);
        assert!(rose.warnings.is_empty());
        assert_eq!(rose.photos.len(), 1);
        assert_eq!(rose.photos[0].file_names.len(), 2);
        assert_eq!(rose.photos[0].display_name, "Rose.JPG");
    }

    #[test]
    fn extra_jpeg_keeps_every_file_independent_and_warns() {
        let result = pair_file_names(&["a.JPG", "a.JPEG", "a.RW2"]);
        assert_eq!(result.photos.len(), 3);
        assert!(result.photos.iter().all(|photo| photo.file_names.len() == 1));
        assert_eq!(result.warnings.len(), 1);
        assert_eq!(result.warnings[0].jpeg_count, 2);
        assert_eq!(result.warnings[0].raw_count, 1);
        assert!(result.warnings[0].message.contains("无法配对"));
    }

    #[test]
    fn hidden_unknown_and_still_images_do_not_pair() {
        let result = pair_file_names(&[
            ".secret.JPG",
            "notes.txt",
            "IMG.JPG",
            "IMG.RW2",
            "IMG.PNG",
            "a.HEIC",
            "a.CR2",
        ]);
        assert!(result.warnings.is_empty());
        assert_eq!(result.photos.len(), 4);
        assert!(result.photos.iter().any(|photo| photo.file_names.len() == 2));
        assert!(result
            .photos
            .iter()
            .any(|photo| photo.file_names == vec!["IMG.PNG".to_string()]));
        assert!(result
            .photos
            .iter()
            .any(|photo| photo.file_names == vec!["a.HEIC".to_string()]));
        assert!(result
            .photos
            .iter()
            .any(|photo| photo.file_names == vec!["a.CR2".to_string()]));
    }
}

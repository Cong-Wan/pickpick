// version: 1.0
// author: wilbur
// decription: 回收站预检与可替换的假移动

//! 这一段不调用 `IFileOperation`。移动由调用方传入的函数完成，
//! 默认假实现只返回待核实，不改磁盘。
//!
//! `NumberOfLinks > 1`、身份或版本对不上、重解析点、父目录变了、
//! 目标不合格，都是整批拒绝。已经标记的删除状态由调用方保留。

use pickpick_core::{FileInstant, TrashFileStatus};
use pickpick_rules::{recycle_operation_flags_valid, RECYCLE_DELETE_FLAGS};

use crate::identity::FileIdentity;

/// 本阶段的移动函数不会调用系统回收站。
pub const CALLS_IFILE_OPERATION: bool = false;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashRoot {
    pub identity: FileIdentity,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashTarget {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub path: String,
    pub identity: FileIdentity,
    pub byte_size: u64,
    pub modified: Option<FileInstant>,
    pub changed: Option<FileInstant>,
    pub checked: bool,
    pub still_deleted: bool,
    pub liked: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashObservation {
    pub relative_name: String,
    pub identity: FileIdentity,
    pub parent: FileIdentity,
    pub byte_size: u64,
    pub modified: Option<FileInstant>,
    pub changed: Option<FileInstant>,
    pub number_of_links: u32,
    pub is_reparse: bool,
    pub is_regular_file: bool,
    pub exists: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashMove<'a> {
    pub path: &'a str,
    pub relative_name: &'a str,
    pub photo_id: &'a str,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TrashMoveEffect {
    Moved { recycle_path: Option<String> },
    Failed(String),
    NeedsVerification(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashFileOutcome {
    pub photo_id: String,
    pub display_name: String,
    pub relative_name: String,
    pub original_path: String,
    pub status: TrashFileStatus,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrashExecution {
    pub flags: u32,
    pub files: Vec<TrashFileOutcome>,
    pub preflight_failure: Option<String>,
    pub moved_relative_names: Vec<String>,
}

struct Stop {
    message: String,
    relative_name: String,
    status: TrashFileStatus,
}

/// 假实现。不删除、不放回，也不猜测回收站里的 `$R` 路径。
pub fn fake_recycle_move(request: &TrashMove) -> TrashMoveEffect {
    TrashMoveEffect::NeedsVerification(format!(
        "{}：假实现未调用 IFileOperation，文件仍在原处",
        request.relative_name
    ))
}

pub fn execute_recycle<F>(
    root: &TrashRoot,
    targets: &[TrashTarget],
    observed_root: &FileIdentity,
    observed: &[TrashObservation],
    mut mover: F,
) -> TrashExecution
where
    F: FnMut(&TrashMove) -> TrashMoveEffect,
{
    let flags = RECYCLE_DELETE_FLAGS;
    if !recycle_operation_flags_valid(flags) || CALLS_IFILE_OPERATION {
        return stopped(
            flags,
            targets,
            Stop {
                message: "回收站标志缺少 FOFX_RECYCLEONDELETE，整批未移动".to_string(),
                relative_name: String::new(),
                status: TrashFileStatus::Failed {
                    message: "回收站标志不合法".to_string(),
                },
            },
        );
    }
    if let Some(stop) = preflight(root, targets, observed_root, observed) {
        return stopped(flags, targets, stop);
    }

    let mut outcomes = Vec::new();
    let mut moved_relative_names = Vec::new();
    let mut stop_reason = "未处理".to_string();
    let mut stopped_early = false;
    for target in targets {
        if stopped_early {
            outcomes.push(unprocessed(target, &stop_reason));
            continue;
        }
        let effect = mover(&TrashMove {
            path: &target.path,
            relative_name: &target.relative_name,
            photo_id: &target.photo_id,
        });
        let verified = matches!(effect, TrashMoveEffect::Moved { recycle_path: Some(_) });
        if verified {
            moved_relative_names.push(target.relative_name.clone());
        }
        outcomes.push(TrashFileOutcome {
            photo_id: target.photo_id.clone(),
            display_name: target.display_name.clone(),
            relative_name: target.relative_name.clone(),
            original_path: target.path.clone(),
            status: status_from(effect),
        });
        if !verified {
            stopped_early = true;
            stop_reason = "前一项没有可信回收对象，已停止后续操作".to_string();
        }
    }
    TrashExecution {
        flags,
        files: outcomes,
        preflight_failure: None,
        moved_relative_names,
    }
}

fn preflight(
    root: &TrashRoot,
    targets: &[TrashTarget],
    observed_root: &FileIdentity,
    observed: &[TrashObservation],
) -> Option<Stop> {
    if root.identity != *observed_root {
        return Some(Stop {
            message: "根目录身份已变化，整批未移动".to_string(),
            relative_name: String::new(),
            status: TrashFileStatus::Failed {
                message: "根目录身份已变化".to_string(),
            },
        });
    }
    let mut seen_paths = Vec::new();
    let mut seen_ids = Vec::new();
    for target in targets {
        let name = target.relative_name.as_str();
        if !target.checked || !target.still_deleted || target.liked {
            return Some(stop_file(
                name,
                format!("{name}：照片未勾选、已不是待删除，或仍被喜欢，整批未移动"),
                TrashFileStatus::Failed {
                    message: format!("{name}：不符合移入条件"),
                },
            ));
        }
        if !is_direct_child(name) {
            return Some(stop_file(
                name,
                format!("{name}：目标路径不属于当前根目录的直接子项"),
                TrashFileStatus::NeedsVerification {
                    message: format!("{name}：目标路径不属于当前根目录"),
                },
            ));
        }
        if seen_paths.iter().any(|path: &String| path == &target.path) {
            return Some(stop_file(
                name,
                format!("{name}：待删除清单中存在重复文件路径"),
                TrashFileStatus::Failed {
                    message: format!("{name}：重复文件路径"),
                },
            ));
        }
        seen_paths.push(target.path.clone());
        let Some(facts) = observed.iter().find(|item| item.relative_name == target.relative_name) else {
            return Some(stop_file(
                name,
                format!("{name}：无法复核目标文件"),
                TrashFileStatus::Failed {
                    message: format!("{name}：无法复核"),
                },
            ));
        };
        if !facts.exists || !facts.is_regular_file {
            return Some(stop_file(
                name,
                format!("{name}：文件已不存在或不是普通文件"),
                TrashFileStatus::NeedsVerification {
                    message: format!("{name}：文件已变化"),
                },
            ));
        }
        if facts.is_reparse {
            return Some(stop_file(
                name,
                format!("{name}：路径是重解析点，整批未移动"),
                TrashFileStatus::Failed {
                    message: format!("{name}：路径是重解析点"),
                },
            ));
        }
        if facts.parent != root.identity {
            return Some(stop_file(
                name,
                format!("{name}：父目录已不是扫描时的目录，整批未移动"),
                TrashFileStatus::NeedsVerification {
                    message: format!("{name}：父目录已变化"),
                },
            ));
        }
        if facts.identity != target.identity
            || facts.byte_size != target.byte_size
            || facts.modified != target.modified
            || facts.changed != target.changed
        {
            return Some(stop_file(
                name,
                format!("{name}：文件版本属性已变化，整批未移动"),
                TrashFileStatus::NeedsVerification {
                    message: format!("{name}：文件版本属性已变化"),
                },
            ));
        }
        if facts.number_of_links > 1 {
            return Some(stop_file(
                name,
                format!("{name}：文件存在硬链接歧义（链接数 {}）", facts.number_of_links),
                TrashFileStatus::Failed {
                    message: format!("{name}：存在硬链接歧义"),
                },
            ));
        }
        if seen_ids.contains(&facts.identity) {
            return Some(stop_file(
                name,
                format!("{name}：与其他目标文件具有相同文件身份"),
                TrashFileStatus::Failed {
                    message: format!("{name}：重复文件身份"),
                },
            ));
        }
        seen_ids.push(facts.identity);
    }
    None
}

pub(crate) fn is_direct_child(name: &str) -> bool {
    !name.is_empty() && name != "." && name != ".." && !name.contains('\\') && !name.contains('/') && !name.contains(':')
}

fn stop_file(relative_name: &str, message: String, status: TrashFileStatus) -> Stop {
    Stop {
        message,
        relative_name: relative_name.to_string(),
        status,
    }
}

fn stopped(flags: u32, targets: &[TrashTarget], stop: Stop) -> TrashExecution {
    let files = targets
        .iter()
        .map(|target| {
            if !stop.relative_name.is_empty() && target.relative_name == stop.relative_name {
                TrashFileOutcome {
                    photo_id: target.photo_id.clone(),
                    display_name: target.display_name.clone(),
                    relative_name: target.relative_name.clone(),
                    original_path: target.path.clone(),
                    status: stop.status.clone(),
                }
            } else {
                unprocessed(target, "预检未通过，未执行移动")
            }
        })
        .collect();
    TrashExecution {
        flags,
        files,
        preflight_failure: Some(stop.message),
        moved_relative_names: Vec::new(),
    }
}

fn unprocessed(target: &TrashTarget, reason: &str) -> TrashFileOutcome {
    TrashFileOutcome {
        photo_id: target.photo_id.clone(),
        display_name: target.display_name.clone(),
        relative_name: target.relative_name.clone(),
        original_path: target.path.clone(),
        status: TrashFileStatus::Unprocessed {
            reason: reason.to_string(),
        },
    }
}

fn status_from(effect: TrashMoveEffect) -> TrashFileStatus {
    match effect {
        TrashMoveEffect::Moved { recycle_path: Some(path) } => TrashFileStatus::Moved {
            result_path: Some(path),
            target_available: true,
        },
        TrashMoveEffect::Moved { recycle_path: None } => TrashFileStatus::NeedsVerification {
            message: format!("{}：没有可信回收对象，未计为已移入", "该项"),
        },
        TrashMoveEffect::Failed(message) => TrashFileStatus::Failed { message },
        TrashMoveEffect::NeedsVerification(message) => TrashFileStatus::NeedsVerification { message },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn identity(file_id: u128) -> FileIdentity {
        FileIdentity {
            volume_serial: 9,
            file_id,
        }
    }

    fn target(name: &str, file_id: u128) -> TrashTarget {
        TrashTarget {
            photo_id: format!("photo-{name}"),
            display_name: name.to_string(),
            relative_name: name.to_string(),
            path: format!("C:\\album\\{name}"),
            identity: identity(file_id),
            byte_size: 12,
            modified: Some(FileInstant {
                seconds: 4,
                nanoseconds: 0,
            }),
            changed: Some(FileInstant {
                seconds: 5,
                nanoseconds: 1,
            }),
            checked: true,
            still_deleted: true,
            liked: false,
        }
    }

    fn observed(target: &TrashTarget, links: u32) -> TrashObservation {
        TrashObservation {
            relative_name: target.relative_name.clone(),
            identity: target.identity,
            parent: identity(1),
            byte_size: target.byte_size,
            modified: target.modified,
            changed: target.changed,
            number_of_links: links,
            is_reparse: false,
            is_regular_file: true,
            exists: true,
        }
    }

    fn root() -> TrashRoot {
        TrashRoot {
            identity: identity(1),
        }
    }

    #[test]
    fn hard_link_rejects_the_whole_batch_without_moving() {
        let files = [target("a.JPG", 10), target("a.RW2", 11)];
        let observed = [observed(&files[0], 1), observed(&files[1], 2)];
        let mut calls = 0;
        let result = execute_recycle(&root(), &files, &identity(1), &observed, |request| {
            calls += 1;
            TrashMoveEffect::Moved {
                recycle_path: Some(request.relative_name.to_string()),
            }
        });
        assert_eq!(calls, 0);
        assert!(!CALLS_IFILE_OPERATION);
        assert!(recycle_operation_flags_valid(result.flags));
        assert_eq!(result.flags & 0x0008_0000, 0x0008_0000);
        assert!(result.moved_relative_names.is_empty());
        let failure = result.preflight_failure.expect("preflight");
        assert!(failure.contains("硬链接"));
        assert!(failure.contains("链接数 2"));
        assert!(matches!(result.files[0].status, TrashFileStatus::Unprocessed { .. }));
        assert!(matches!(result.files[1].status, TrashFileStatus::Failed { .. }));
    }

    #[test]
    fn fake_move_stops_after_the_first_unmoved_file() {
        let files = [target("a.JPG", 10), target("a.RW2", 11), target("b.JPG", 12)];
        let observed = [
            observed(&files[0], 1),
            observed(&files[1], 1),
            observed(&files[2], 1),
        ];
        let mut calls = 0;
        let result = execute_recycle(&root(), &files, &identity(1), &observed, |_| {
            calls += 1;
            if calls == 1 {
                TrashMoveEffect::Moved { recycle_path: None }
            } else {
                fake_recycle_move(&TrashMove {
                    path: "C:\\album\\a.RW2",
                    relative_name: "a.RW2",
                    photo_id: "photo-a.RW2",
                })
            }
        });
        assert_eq!(calls, 1);
        assert!(result.preflight_failure.is_none());
        assert!(result.moved_relative_names.is_empty());
        assert!(!result.files[0].status.is_moved());
        assert!(matches!(result.files[0].status, TrashFileStatus::NeedsVerification { .. }));
        assert!(matches!(result.files[1].status, TrashFileStatus::Unprocessed { .. }));
        assert!(matches!(result.files[2].status, TrashFileStatus::Unprocessed { .. }));
    }

    #[test]
    fn liked_reparse_parent_and_duplicate_identity_reject_the_batch() {
        let mut liked = target("liked.JPG", 10);
        liked.liked = true;
        let liked_result = execute_recycle(&root(), &[liked], &identity(1), &[], fake_recycle_move);
        assert!(liked_result.preflight_failure.unwrap().contains("喜欢"));

        let file = target("link.JPG", 10);
        let mut facts = observed(&file, 1);
        facts.is_reparse = true;
        let reparse = execute_recycle(&root(), &[file.clone()], &identity(1), &[facts], fake_recycle_move);
        assert!(reparse.preflight_failure.unwrap().contains("重解析点"));

        let mut moved_parent = observed(&file, 1);
        moved_parent.parent = identity(99);
        let parent = execute_recycle(&root(), &[file.clone()], &identity(1), &[moved_parent], fake_recycle_move);
        assert!(parent.preflight_failure.unwrap().contains("父目录"));

        let twin = target("copy.JPG", 10);
        let duplicate = execute_recycle(
            &root(),
            &[file.clone(), twin.clone()],
            &identity(1),
            &[observed(&file, 1), observed(&twin, 1)],
            fake_recycle_move,
        );
        assert!(duplicate.preflight_failure.unwrap().contains("相同文件身份"));
        assert!(duplicate.moved_relative_names.is_empty());
    }
}

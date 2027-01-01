// version: 1.0
// author: wilbur
// decription: 用独立进程和真实 JPEG 验证 Windows 图库分析历史与选片状态
#![allow(non_snake_case)]

use pickpick_core::{AppDialog, AppRoute, GroupingSource, ModeContext, ReviewBook};
use pickpick_platform::{historyDir, loadHistoryIndex, loadSnapshotHistory, storeSnapshotHistory};
use pickpick_rules::ReviewKeyDecision::{KeepLeft, LikeAndKeep};
use pickpick_ui::{ControlId::*, Shell};
use std::env;
use std::fs::{self, File};
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

fn import(shell: &mut Shell, path: &Path) {
    shell.accept_drop(&[path.to_owned()]);
    assert!(matches!(shell.dialog, Some(AppDialog::Mode(ModeContext::Candidate { .. }))), "{:?}", shell.notice);
}

fn waitForAnalysis(shell: &mut Shell) {
    let start = Instant::now();
    while shell.route == AppRoute::Analysis {
        assert!(start.elapsed() < Duration::from_secs(90));
        shell.pump();
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn pick(shell: &mut Shell, path: &Path, reuse: bool) {
    let start = Instant::now();
    let calls = shell.analysis_calls;
    import(shell, path);
    shell.on_control(ChoosePick, 1000);
    assert_eq!(shell.route == AppRoute::Groups, reuse, "进入挑选后的页面与预期不符");
    waitForAnalysis(shell);
    let polls = shell.analysis_calls - calls;
    println!("{} elapsedMs={} analysisPumps={polls}", path.display(), start.elapsed().as_millis());
    assert_eq!(shell.route, AppRoute::Groups, "{:?}", shell.failure);
    assert_eq!(polls == 0, reuse, "分析循环次数与预期不符");
    let snapshot = shell.snapshot.as_ref().unwrap();
    assert_eq!(snapshot.source, GroupingSource::Similarity);
    assert_eq!(snapshot.manifest_revision, shell.revision);
    assert_eq!(Some(snapshot.request_id), shell.request_id);
    assert_eq!(snapshot.library_id, shell.manifest.as_ref().unwrap().library_id);
    assert!(shell.dialog.is_none() && shell.trash.is_none());
}

fn switchFolders(a: &Path, b: &Path) {
    let mut shell = Shell::new();
    assert!(loadHistoryIndex().is_empty());
    pick(&mut shell, a, false);
    let mut first = shell.snapshot.clone().unwrap();
    assert_eq!(first.days.len(), 2);
    let solo = first.days[0].normal_group.as_ref().unwrap();
    let pair = &first.days[1].similar_groups[0];
    shell.on_control(OpenGroup(solo.group_id.clone()), 2000);
    shell.on_control(Decide(LikeAndKeep), 3000);
    shell.on_control(Back, 4000);
    shell.on_control(SelectDay(first.days[1].day_key.clone()), 5000);
    shell.on_control(OpenGroup(pair.group_id.clone()), 6000);
    shell.on_control(Decide(KeepLeft), 7000);
    assert_eq!(shell.route, AppRoute::Buffer, "{:?}", shell.notice);
    shell.on_control(Back, 8000);
    let marks = shell.reviews.clone();
    let day = shell.selected_day.clone();
    pick(&mut shell, b, false);
    assert_ne!(first.library_id, shell.snapshot.as_ref().unwrap().library_id);
    assert_eq!(shell.reviews, ReviewBook::default());
    shell.on_control(Back, 10000);
    pick(&mut shell, a, true);
    assert_ne!(first.manifest_revision, shell.revision);
    first.manifest_revision = shell.revision;
    first.request_id = shell.request_id.unwrap();
    assert_eq!(shell.snapshot.as_ref(), Some(&first));
    assert_eq!(shell.reviews, marks);
    assert_eq!(shell.selected_day, day);
    shell.on_control(Back, 11000);
    import(&mut shell, b);
    shell.on_control(ChoosePreview, 12000);
    shell.on_control(ToggleLike, 13000);
    shell.on_control(ToggleFavorites, 13500);
    shell.on_control(SwitchPick, 14000);
    assert_eq!(shell.route, AppRoute::Groups);
    assert_eq!(shell.reviews.counts(&shell.preview_order()).liked, 1);
    shell.close_window();
}

fn reopen(a: &Path, b: &Path) {
    let mut shell = Shell::new();
    let entries = loadHistoryIndex();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0].name, entries[1].name);
    assert_ne!(entries[0].displayPath, entries[1].displayPath);
    let item = entries.iter().find(|entry| entry.photoCount == 1).unwrap();
    shell.on_control(HistoryOpen, 1000);
    assert_eq!(shell.dialog, Some(AppDialog::History));
    shell.on_control(HistoryEntry(item.libraryId.clone()), 2000);
    assert!(matches!(shell.dialog, Some(AppDialog::Mode(ModeContext::Candidate { .. }))));
    shell.on_control(ChoosePick, 3000);
    assert_eq!(shell.route, AppRoute::Groups);
    assert_eq!(shell.analysis_calls, 0);
    assert_eq!(shell.manifest.as_ref().unwrap().library_id, item.libraryId);
    assert_eq!(Path::new(&item.displayPath), b);
    let bCounts = shell.reviews.counts(&shell.preview_order());
    assert_eq!((bCounts.total, bCounts.liked, bCounts.processed()), (1, 1, 0));
    assert!(shell.viewer.favorites_only);
    assert_eq!(shell.viewer.photo_id.as_ref(), shell.preview_order().first());
    shell.on_control(Back, 2000);
    pick(&mut shell, a, true);
    let aCounts = shell.reviews.counts(&shell.preview_order());
    assert_eq!((aCounts.total, aCounts.kept, aCounts.liked, aCounts.deleted), (3, 2, 1, 1));
    let day = &shell.snapshot.as_ref().unwrap().days[1];
    assert_eq!(shell.selected_day.as_ref(), Some(&day.day_key));
    let group = day.similar_groups[0].group_id.clone();
    shell.on_control(TrashOpen, 3000);
    let trash = shell.trash.as_ref().unwrap();
    assert_eq!(trash.rows.len(), 1);
    assert!(trash.selected.is_empty());
    shell.on_control(CancelDialog, 4000);
    shell.on_control(OpenGroup(group), 5000);
    shell.on_control(Undo, 6000);
    assert_eq!(shell.route, AppRoute::Review);
    assert_eq!(shell.reviews.counts(&shell.preview_order()).deleted, 0);
    shell.close_window();
}

fn interrupted(path: &Path) {
    let mut shell = Shell::new();
    shell.on_control(Sample("coastWalk".to_owned()), 1000);
    shell.on_control(ChoosePick, 2000);
    assert_eq!(shell.route, AppRoute::Groups);
    shell.on_control(Back, 3000);
    import(&mut shell, path);
    shell.on_control(ChoosePick, 4000);
    assert_eq!(shell.route, AppRoute::Analysis);
    shell.pump();
    shell.on_control(CancelAnalysis, 5000);
    assert!(shell.snapshot.is_none());
    shell.close_window();
    let mut preview = Shell::new();
    import(&mut preview, path);
    preview.on_control(ChoosePreview, 1000);
    preview.on_control(ToggleLike, 2000);
    preview.close_window();
    assert!(!historyDir().unwrap().exists());
}

fn recentFolders(shell: &mut Shell, root: &Path, source: &Path) {
    let parent = root.join("长路径与空格 测试".repeat(8));
    for index in 1..=13 {
        let folder = parent.join(format!("拍摄记录 {index:02}"));
        fs::create_dir_all(&folder).unwrap();
        makePhoto(source, &folder.join("sample.jpg"), index);
        pick(shell, &folder, false);
        shell.on_control(Back, 3000);
    }
    let entries = loadHistoryIndex();
    assert_eq!(entries.len(), 12);
    assert_eq!(entries[0].name, "拍摄记录 13");
    assert_eq!(entries[11].name, "拍摄记录 02");
    shell.on_control(HistoryOpen, 4000);
    shell.on_control(TrashScroll(7), 5000);
    let last = &entries[11];
    shell.on_control(TrashShowFull(last.displayPath.clone()), 6000);
    assert_eq!(shell.full_text.as_ref(), Some(&last.displayPath));
    shell.on_control(CancelDialog, 7000);
    assert_eq!(shell.dialog, Some(AppDialog::History));
    shell.on_control(HistoryEntry(last.libraryId.clone()), 8000);
    shell.on_control(ChoosePick, 9000);
    assert_eq!(shell.route, AppRoute::Groups);
    assert_eq!(shell.snapshot.as_ref().unwrap().library_id, last.libraryId);
    shell.on_control(Back, 10000);
    pick(shell, &parent.join("拍摄记录 01"), true);
    let entries = loadHistoryIndex();
    assert_eq!(entries.len(), 12);
    assert_eq!(entries[0].name, "拍摄记录 01");
    assert_eq!(entries[1].name, "拍摄记录 02");
}

fn checkPhase(root: &Path, phase: &str) {
    let a = root.join("甲/同名 图库");
    let b = root.join("乙/同名 图库");
    let mut shell = Shell::new();
    match phase {
        "cancel" => return interrupted(&a),
        "switch" => return switchFolders(&a, &b),
        "restart" => return reopen(&a, &b),
        "failed" => {
            shell.accept_drop(&[root.join("empty")]);
            assert!(shell.candidate.is_none() && shell.notice.is_some());
            import(&mut shell, &root.join("broken"));
            shell.on_control(ChoosePick, 1000);
            waitForAnalysis(&mut shell);
            assert_eq!(shell.route, AppRoute::Failure);
            assert!(shell.snapshot.is_none());
            assert!(!historyDir().unwrap().exists());
        }
        "undo" => {
            pick(&mut shell, &a, true);
            let counts = shell.reviews.counts(&shell.preview_order());
            assert_eq!((counts.kept, counts.deleted), (1, 0));
        }
        "offline" => {
            let item = loadHistoryIndex().into_iter().find(|entry| entry.photoCount == 1).unwrap();
            shell.on_control(HistoryOpen, 1000);
            shell.on_control(HistoryEntry(item.libraryId), 2000);
            assert!(shell.notice.is_some() && shell.candidate.is_none());
            assert_eq!(shell.route, AppRoute::Home);
            pick(&mut shell, &a, true);
        }
        "manual" => {
            pick(&mut shell, &a, true);
            let first = shell.snapshot.clone();
            let saved = loadSnapshotHistory(&first.as_ref().unwrap().library_id).unwrap();
            shell.on_control(Reanalyze, 2000);
            assert_eq!(shell.route, AppRoute::Analysis);
            shell.pump();
            shell.on_control(CancelAnalysis, 3000);
            assert_eq!(shell.route, AppRoute::Groups);
            assert_eq!(first, shell.snapshot);
            assert_eq!(first.as_ref().map(|snapshot| snapshot.request_id), shell.request_id);
            assert_eq!(loadSnapshotHistory(&saved.snapshot.library_id).unwrap().snapshot, saved.snapshot);
            shell.on_control(Reanalyze, 4000);
            assert_eq!(shell.route, AppRoute::Analysis);
            waitForAnalysis(&mut shell);
            assert_eq!(shell.route, AppRoute::Groups);
            assert_ne!(first.unwrap().request_id, shell.request_id.unwrap());
            assert_eq!(shell.reviews.counts(&shell.preview_order()).liked, 1);
        }
        "corruptProgress" => {
            let item = loadHistoryIndex().into_iter().find(|entry| entry.photoCount == 1).unwrap();
            let file = historyDir().unwrap().join(format!("{}.prog", item.libraryId));
            let mut progress = fs::read(&file).unwrap();
            *progress.last_mut().unwrap() ^= 1;
            fs::write(&file, &progress).unwrap();
            pick(&mut shell, &b, true);
            assert!(shell.notice.as_deref().is_some_and(|text| text.contains("进度")));
            assert_eq!(shell.reviews, ReviewBook::default());
            assert!(!shell.viewer.favorites_only);
            shell.on_control(Back, 1000);
            assert_eq!(fs::read(file).unwrap(), progress);
            pick(&mut shell, &a, true);
            assert_eq!(shell.reviews.counts(&shell.preview_order()).liked, 1);
        }
        "invalidGroup" => {
            let item = loadHistoryIndex().into_iter().find(|entry| entry.photoCount == 4).unwrap();
            let mut record = loadSnapshotHistory(&item.libraryId).unwrap();
            record.snapshot.days[0].ordered_ids.clear();
            storeSnapshotHistory(&record).unwrap();
            pick(&mut shell, &a, false);
        }
        "corruptIndex" => {
            fs::write(historyDir().unwrap().join("index.bin"), b"truncated").unwrap();
            assert!(loadHistoryIndex().is_empty());
            pick(&mut shell, &a, true);
            assert_eq!(loadHistoryIndex().len(), 1);
        }
        "recent" => recentFolders(&mut shell, root, &b.join("solo.jpg")),
        "config" => pick(&mut shell, &b, false),
        "unwritable" => {
            pick(&mut shell, &b, false);
            assert!(shell.notice.as_deref().is_some_and(|text| text.contains("保存失败")));
            let group = &shell.snapshot.as_ref().unwrap().days[0].normal_group.as_ref().unwrap().group_id;
            shell.on_control(OpenGroup(group.clone()), 2000);
            shell.on_control(Decide(LikeAndKeep), 3000);
            assert_eq!(shell.reviews.counts(&shell.preview_order()).kept, 1);
        }
        "changed" => {
            pick(&mut shell, &a, false);
            assert_eq!(shell.preview_order().len(), 4);
            let counts = shell.reviews.counts(&shell.preview_order());
            assert_eq!((counts.kept, counts.liked, counts.deleted), (1, 1, 0));
            let day = &shell.snapshot.as_ref().unwrap().days[0];
            let extra = day.normal_group.as_ref().unwrap().group_id.clone();
            shell.on_control(SelectDay(day.day_key.clone()), 5000);
            shell.on_control(OpenGroup(extra.clone()), 6000);
            shell.on_control(Decide(LikeAndKeep), 7000);
            assert_eq!(shell.reviews.group_review(&extra).history.len(), 1);
        }
        "replaced" => {
            pick(&mut shell, &a, false);
            let counts = shell.reviews.counts(&shell.preview_order());
            assert_eq!((counts.kept, counts.liked, counts.deleted), (1, 1, 0));
            let extra = shell.snapshot.as_ref().unwrap().days[0].normal_group.as_ref().unwrap();
            assert_eq!(shell.reviews.photo(&extra.member_ids[0]), Default::default());
            for group in shell.snapshot.as_ref().unwrap().days.iter().flat_map(|day| day.groups()) {
                assert!(shell.reviews.group_review(&group.group_id).history.is_empty());
            }
        }
        "corrupt" => {
            let item = loadHistoryIndex().into_iter().find(|entry| entry.photoCount == 4).unwrap();
            fs::write(historyDir().unwrap().join(format!("{}.snap", item.libraryId)), b"truncated").unwrap();
            pick(&mut shell, &a, false);
            assert_eq!(shell.reviews.counts(&shell.preview_order()).liked, 1);
        }
        "repaired" => pick(&mut shell, &a, true),
        "removed" => {
            pick(&mut shell, &a, false);
            assert_eq!(shell.preview_order().len(), 3);
            assert_eq!(shell.reviews.counts(&shell.preview_order()).liked, 1);
        }
        "paired" | "pairedReuse" => {
            pick(&mut shell, &a, phase == "pairedReuse");
            let manifest = shell.manifest.as_ref().unwrap();
            assert_eq!(manifest.photos.len(), 3);
            assert_eq!(manifest.photos.iter().filter(|photo| photo.files.len() == 2).count(), 1);
            assert_eq!(shell.reviews.counts(&shell.preview_order()).liked, 0);
        }
        _ => panic!("无法识别的检查阶段"),
    }
    shell.close_window();
}

fn makePhoto(source: &Path, path: &Path, day: u64) {
    fs::copy(source, path).unwrap();
    File::options().write(true).open(path).unwrap()
        .set_modified(UNIX_EPOCH + Duration::from_secs(1_750_000_000 + 86400 * day)).unwrap();
}

fn main() {
    let mut args = env::args_os().skip(1);
    let input = args.next().expect("缺少生成的 JPEG 路径");
    let path = Path::new(&input);
    let temp = Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(4).unwrap().join(".tmp");
    if let Some(phase) = args.next() {
        assert_eq!(path.parent(), Some(temp.as_path()));
        assert!(path.file_name().unwrap().to_string_lossy().starts_with("analysisHistoryCheck-"));
        let profile = if phase == "unwritable" { "blocked" } else { "profile" };
        assert_eq!(env::var_os("LOCALAPPDATA").unwrap(), path.join(profile).into_os_string());
        checkPhase(path, phase.to_str().unwrap());
        return;
    }
    let nonce = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
    let root = temp.join(format!("analysisHistoryCheck-{}-{nonce}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let a = root.join("甲/同名 图库");
    let b = root.join("乙/同名 图库");
    fs::create_dir_all(&a).unwrap();
    fs::create_dir_all(&b).unwrap();
    makePhoto(path, &a.join("solo.jpg"), 2);
    makePhoto(path, &a.join("pair1.jpg"), 1);
    makePhoto(path, &a.join("pair2.jpg"), 1);
    makePhoto(path, &b.join("solo.jpg"), 2);
    let run = |phase: &str| {
        let profile = if phase == "unwritable" { "blocked" } else { "profile" };
        let result = Command::new(env::current_exe().unwrap()).arg(&root).arg(phase)
            .env("LOCALAPPDATA", root.join(profile))
            .env("PICKPICK_PROTECT_INDEX", root.join("protect-index"))
            .env("PICKPICK_CANDIDATE", if phase == "config" { "full" } else { "hybrid" })
            .env("PICKPICK_MATCHER", "cpu").env("PICKPICK_RAW", "auto").status().unwrap();
        assert!(result.success(), "阶段失败 {phase}");
        println!("{phase} ok");
    };
    fs::create_dir(root.join("empty")).unwrap();
    fs::create_dir(root.join("broken")).unwrap();
    fs::write(root.join("broken/bad.jpg"), [0, 1, 2, 3, 4]).unwrap();
    run("cancel");
    run("failed");
    run("switch");
    run("restart");
    run("undo");
    run("manual");
    run("corruptProgress");
    fs::rename(&b, root.join("offline")).unwrap();
    run("offline");
    fs::rename(root.join("offline"), &b).unwrap();
    let original = fs::read(path).unwrap();
    for folder in [&a, &b] {
        for file in fs::read_dir(folder).unwrap() {
            assert!(fs::read(file.unwrap().path()).unwrap() == original);
        }
    }
    assert_eq!(fs::read_dir(&a).unwrap().count(), 3);
    assert_eq!(fs::read_dir(&b).unwrap().count(), 1);
    assert!(!root.join("protect-index").exists());
    makePhoto(path, &a.join("extra.jpg"), 3);
    run("changed");
    fs::rename(a.join("extra.jpg"), root.join("previousExtra.jpg")).unwrap();
    makePhoto(path, &a.join("extra.jpg"), 3);
    run("replaced");
    run("corrupt");
    run("repaired");
    run("invalidGroup");
    run("config");
    run("corruptIndex");
    fs::rename(a.join("extra.jpg"), root.join("movedExtra.jpg")).unwrap();
    run("removed");
    let raw = path.with_file_name("sample.rw2");
    fs::copy(&raw, a.join("SOLO.RW2")).unwrap();
    run("paired");
    run("pairedReuse");
    assert!(fs::read(a.join("SOLO.RW2")).unwrap() == fs::read(raw).unwrap());
    assert!(fs::read(a.join("solo.jpg")).unwrap() == original);
    fs::write(root.join("blocked"), b"file").unwrap();
    run("unwritable");
    run("recent");
    assert!(!root.join("protect-index").exists());
    println!("analysisHistoryCheck passed {}", root.display());
}

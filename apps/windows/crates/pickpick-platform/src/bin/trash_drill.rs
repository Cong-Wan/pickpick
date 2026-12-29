// version: 1.1
// author: wilbur
// decription: 只在 trash-drill 新副本上验收副本回收和暂存放回

//! 仅 --shell 在本工作树的 .tmp/trashDrill 下生成随机副本。
//! 只把这些新副本交给保护流程。不碰真实图库，不永久删除，也不清空回收站。
//! 回收站里留下的是副本。应用放回只归位保护目录中的暂存原件。
//! `--restore-only` 只调用重启放回，不调用 `run`，因此不会续删。

use std::fs;
use std::io::Write;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use windows_sys::Win32::Storage::FileSystem::{FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_SHARE_READ, FILE_SHARE_WRITE};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use pickpick_platform::{
    new_token, open_recorded_dir, reconcile_lines, restore_next_staged, restore_one, run, shell_delete_flags,
    shell_recycle_move, shell_restore_recorded, scan_directory, ImportZone, ProtectRequest, ProtectTarget, ScanOptions,
    StopAfter, TrashMove,
};
use pickpick_rules::{
    post_delete_succeeded, FOFX_RECYCLEONDELETE, RECYCLE_DELETE_FLAGS, TSF_DELETE_RECYCLE_IF_POSSIBLE,
};
use sha2::{Digest, Sha256};

fn main() {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let result = match args.as_slice() {
        [mode] if mode == "--shell" => run_main().map(|_| println!("全部通过")),
        [mode, run, token, proof] if mode == "--restore-only" => restore_only_main(run, token, proof),
        _ => Err("仅 --shell 可启动副本验收。放回须由本轮父进程启动".into()),
    };
    if let Err(message) = result {
        eprintln!("未通过：{message}");
        std::process::exit(1);
    }
}

#[allow(non_snake_case)]
fn directoryProof(path: &Path) -> Result<String, String> {
    let dir = pickpick_platform::refresh_directory(&path.to_string_lossy()).map_err(|error| error.message)?;
    Ok(format!("{:x}-{:x}", dir.volume_serial, dir.file_id))
}

#[allow(non_snake_case)]
fn restoreProof(run: &Path, index: &Path, token: &str) -> Result<String, String> {
    let journal = index.join(format!("{token}.journal"));
    assert_inside(&journal, index)?;
    Ok(format!("{}-{}-{}", directoryProof(run)?, directoryProof(index)?, hash_file(&journal)?))
}

fn restore_only_main(run: &str, token: &str, proof: &str) -> Result<(), String> {
    if [run, token].iter().any(|id| id.len() != 32 || !id.bytes().all(|c| c.is_ascii_hexdigit())) {
        return Err("无效的本轮标识".into());
    }
    let root = drill_root()?;
    let dir = root.join(run);
    let index = dir.join("index");
    if std::env::var_os("PICKPICK_PROTECT_INDEX").as_deref() != Some(index.as_os_str()) {
        return Err("缺少本轮独立索引".into());
    }
    assert_inside(&dir, &root)?;
    assert_inside(&index, &dir)?;
    if restoreProof(&dir, &index, token)? != proof {
        return Err("目录身份或回收记录已变化".into());
    }
    let report = restore_one(token, "pair.JPG", StopAfter::RunToEnd);
    println!("{}", report.note);
    if report.stage == "restored" { Ok(()) } else { Err(report.note) }
}

fn run_main() -> Result<(), String> {
    let flags = shell_delete_flags();
    if flags != RECYCLE_DELETE_FLAGS || flags & FOFX_RECYCLEONDELETE == 0 {
        return Err(format!("回收标志不正确：{flags:#x}"));
    }
    let root = drill_root()?;
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|error| error.to_string())?.as_millis();
    let nonce = new_token()?;
    let run_dir = root.join(&nonce);
    fs::create_dir(&run_dir).map_err(|error| format!("无法创建副本目录：{error}"))?;
    assert_inside(&run_dir, &root)?;
    let index = run_dir.join("index");
    fs::create_dir(&index).map_err(|error| format!("无法创建索引目录：{error}"))?;
    assert_inside(&index, &run_dir)?;
    // Keep both directory identities stable until the child has exited.
    let _locks = [&run_dir, &index].map(|path| fs::OpenOptions::new().read(true)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS).share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .open(path)).into_iter().collect::<Result<Vec<_>, _>>().map_err(|e| e.to_string())?;
    std::env::set_var("PICKPICK_PROTECT_INDEX", &index);
    println!("只操作 {}", run_dir.display());
    println!("索引 {}", index.display());

    let pair_jpg = b"pickpick-drill-jpg-v1\n";
    let pair_rw2 = b"pickpick-drill-rw2-v1\n";
    let keep = b"pickpick-drill-keep-v1\n";
    let busy = b"pickpick-drill-busy-v1\n";
    let untouched = b"pickpick-drill-untouched-v1\n";
    let side_jpg = b"pickpick-drill-side-jpg-v1\n";
    let side_rw2 = b"pickpick-drill-side-rw2-v1\n";
    let outside_bytes = b"pickpick-drill-outside-v1\n";
    write_copy(&run_dir, "pair.JPG", pair_jpg)?;
    write_copy(&run_dir, "pair.RW2", pair_rw2)?;
    write_copy(&run_dir, "keep.JPG", keep)?;
    write_copy(&run_dir, "busy.JPG", busy)?;
    write_copy(&run_dir, "untouched.txt", untouched)?;
    write_copy(&run_dir, "side.JPG", side_jpg)?;
    write_copy(&run_dir, "side.RW2", side_rw2)?;
    let outside = root.join(format!("outside-{stamp}"));
    fs::create_dir(&outside).map_err(|error| format!("无法创建同名对照目录：{error}"))?;
    assert_inside(&outside, &root)?;
    write_copy(&outside, "pair.JPG", outside_bytes)?;
    let keep_hash = hash_file(&run_dir.join("keep.JPG"))?;
    let untouched_hash = hash_file(&run_dir.join("untouched.txt"))?;
    let outside_hash = hash_file(&outside.join("pair.JPG"))?;

    let library = scan_directory(&run_dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let pair = protect_files(
        &library,
        &["pair.JPG", "pair.RW2"],
        &[pair_jpg, pair_rw2],
    )?;
    println!("成对回收 Pre={:#x} Post={:#x}", pair.pre_flags, pair.post_hr);
    println!("回收凭据 {}", pair.parsing.join(" | "));
    expect_absent(&run_dir.join("pair.JPG"))?;
    expect_absent(&run_dir.join("pair.RW2"))?;
    expect_hash(&run_dir.join("keep.JPG"), &keep_hash)?;
    expect_hash(&run_dir.join("untouched.txt"), &untouched_hash)?;
    expect_hash(&outside.join("pair.JPG"), &outside_hash)?;
    expect_bytes(&run_dir.join("side.JPG"), side_jpg)?;
    expect_bytes(&run_dir.join("side.RW2"), side_rw2)?;
    let pending = reconcile_lines();
    if !pending.iter().any(|line| line.contains("未完成") && line.contains("pair.JPG")) {
        return Err(format!("启动对账没有看到未完成的 pair.JPG：{pending:?}"));
    }
    println!("对账 {} 行", pending.len());

    let child = Command::new(std::env::current_exe().map_err(|error| error.to_string())?)
        .arg("--restore-only").arg(&nonce).arg(&pair.token).arg(restoreProof(&run_dir, &index, &pair.token)?)
        .env("PICKPICK_PROTECT_INDEX", &index)
        .output()
        .map_err(|error| format!("无法启动重启放回：{error}"))?;
    let child_out = String::from_utf8_lossy(&child.stdout);
    let child_err = String::from_utf8_lossy(&child.stderr);
    if !child.status.success() {
        return Err(format!("重启放回进程失败：{child_out}{child_err}"));
    }
    println!("重启放回 {child_out}");
    expect_bytes(&run_dir.join("pair.JPG"), pair_jpg)?;
    expect_absent(&run_dir.join("pair.RW2"))?;
    let second = restore_next_staged();
    println!("第二次放回 {second}");
    if !second.contains("pair.RW2") || !second.contains("已按原件身份归位") {
        return Err(second);
    }
    expect_bytes(&run_dir.join("pair.RW2"), pair_rw2)?;
    let again = restore_one(&pair.token, "pair.JPG", StopAfter::RunToEnd);
    if again.stage != "restored" {
        return Err(format!("重复放回 pair.JPG 不应再移动：{}", again.note));
    }
    expect_bytes(&run_dir.join("pair.JPG"), pair_jpg)?;
    expect_bytes(&run_dir.join("pair.RW2"), pair_rw2)?;
    if again.recycle_parsing.is_empty() {
        return Err("应用放回把回收凭据清掉了".to_string());
    }
    let idle = restore_next_staged();
    if !idle.contains("没有可放回") {
        return Err(format!("没有剩余暂存时不应再移动：{idle}"));
    }
    expect_hash(&run_dir.join("keep.JPG"), &keep_hash)?;
    expect_hash(&outside.join("pair.JPG"), &outside_hash)?;

    let busy_report = protect_files(&library, &["busy.JPG"], &[busy])?;
    println!("busy 回收 {}", busy_report.parsing.join(" | "));
    expect_absent(&run_dir.join("busy.JPG"))?;
    let occupant = b"pickpick-drill-occupant-v1\n";
    write_copy(&run_dir, "busy.JPG", occupant)?;
    let occupied = restore_one(&busy_report.token, "busy.JPG", StopAfter::RunToEnd);
    if occupied.stage == "restored" || !occupied.note.contains("未覆盖") {
        return Err(format!("原路径被占用时不应放回：{}", occupied.note));
    }
    expect_bytes(&run_dir.join("busy.JPG"), occupant)?;
    let held = run_dir.join("busy-held.JPG");
    fs::rename(run_dir.join("busy.JPG"), &held).map_err(|error| format!("无法挪开占用文件：{error}"))?;
    let restored = restore_one(&busy_report.token, "busy.JPG", StopAfter::RunToEnd);
    if restored.stage != "restored" {
        return Err(format!("挪开占用文件后放回应成功：{}", restored.note));
    }
    expect_bytes(&run_dir.join("busy.JPG"), busy)?;
    expect_bytes(&held, occupant)?;

    let fresh = scan_directory(&run_dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let side = protect_files(&fresh, &["side.JPG"], &[side_jpg])?;
    println!("单侧回收 {}", side.parsing.join(" | "));
    expect_absent(&run_dir.join("side.JPG"))?;
    expect_bytes(&run_dir.join("side.RW2"), side_rw2)?;
    let side_back = restore_one(&side.token, "side.JPG", StopAfter::RunToEnd);
    if side_back.stage != "restored" {
        return Err(format!("单侧放回失败：{}", side_back.note));
    }
    expect_bytes(&run_dir.join("side.JPG"), side_jpg)?;
    expect_bytes(&run_dir.join("side.RW2"), side_rw2)?;

    fs::hard_link(run_dir.join("keep.JPG"), run_dir.join("keep-link.JPG")).map_err(|error| format!("无法创建硬链接：{error}"))?;
    let linked = scan_directory(&run_dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let hard = run(
        &ProtectRequest {
            token: new_token()?,
            library_id: linked.manifest.library_id.clone(),
            day_key: "drill".to_string(),
            root: linked.root.clone(),
            targets: vec![target_for(&linked, "keep.JPG")?],
        },
        StopAfter::RunToEnd,
    );
    if hard.files.iter().any(|file| file.stage == "staged" || file.stage == "recycled") {
        return Err(format!("硬链接不应进入回收或暂存：{}", hard.notice));
    }
    expect_hash(&run_dir.join("keep.JPG"), &keep_hash)?;
    expect_hash(&run_dir.join("keep-link.JPG"), &keep_hash)?;
    println!("硬链接已拒绝：{}", hard.notice);

    let direct = shell_recycle_move(&TrashMove {
        path: &run_dir.join("untouched.txt").display().to_string(),
        relative_name: "untouched.txt",
        photo_id: "untouched",
    });
    match direct {
        pickpick_platform::TrashMoveEffect::Failed(message) if message.contains("拒绝直接回收原路径") => {}
        other => return Err(format!("直接回收原路径应被拒绝：{other:?}")),
    }
    expect_hash(&run_dir.join("untouched.txt"), &untouched_hash)?;
    let blocked = shell_restore_recorded("pair.JPG", &run_dir.join("pair.JPG").display().to_string(), Some(pair.parsing.first().map(String::as_str).unwrap_or("")));
    match blocked {
        pickpick_core::TrashRestoreFileStatus::Failed { message } if message.contains("不使用回收站") => {}
        other => return Err(format!("应用放回不应消耗回收站副本：{other:?}")),
    }
    expect_bytes(&run_dir.join("pair.JPG"), pair_jpg)?;
    expect_batch_stops(&root, stamp)?;
    expect_crash_before_journal(&root, stamp)?;
    expect_root_replaced(&root, stamp)?;
    match open_recorded_dir(r"C:\Windows") {
        Err(message) if message.contains("以外") => {}
        other => return Err(format!("任意路径不应打开：{other:?}")),
    }
    try_reparse(&root, stamp)?;
    println!("回收站副本按设计保留，本程序不清空回收站。");
    Ok(())
}

struct RecycleProof {
    token: String,
    parsing: Vec<String>,
    pre_flags: u32,
    post_hr: i32,
}

fn protect_files(library: &pickpick_platform::ScannedLibrary, names: &[&str], bytes: &[&[u8]]) -> Result<RecycleProof, String> {
    let token = new_token()?;
    let targets = names.iter().copied().map(|name| target_for(library, name)).collect::<Result<Vec<_>, _>>()?;
    let report = run(
        &ProtectRequest {
            token: token.clone(),
            library_id: library.manifest.library_id.clone(),
            day_key: "drill".to_string(),
            root: library.root.clone(),
            targets,
        },
        StopAfter::RunToEnd,
    );
    if !report.notice.is_empty() && report.files.iter().any(|file| file.stage != "staged") {
        return Err(report.notice);
    }
    let mut parsing = Vec::new();
    let mut pre_flags = 0;
    let mut post_hr = 0;
    for (index, name) in names.iter().enumerate() {
        let file = report.files.iter().find(|file| file.relative_name == *name).ok_or_else(|| format!("没有 {name} 的结果"))?;
        if report.protect_dir.is_empty()
            || !report.protect_dir.to_ascii_lowercase().contains("\\restore")
            || report.protect_dir.to_ascii_lowercase().ends_with("\\work")
        {
            return Err(format!("保护目录不应指向空的工作目录：{}", report.protect_dir));
        }
        if file.stage != "staged" {
            return Err(format!("{name} 未暂存：{} {}", file.stage, file.note));
        }
        if file.pre_flags & TSF_DELETE_RECYCLE_IF_POSSIBLE == 0 || !post_delete_succeeded(file.post_hr) || file.recycle_parsing.is_empty() {
            return Err(format!("{name} 的回收回调不可信：Pre {:#x} Post {:#x} {}", file.pre_flags, file.post_hr, file.note));
        }
        let staged = fs::read(&file.staged_path).map_err(|error| format!("无法读取暂存 {}：{error}", file.staged_path))?;
        if staged != bytes[index] {
            return Err(format!("{name} 的暂存内容不一致"));
        }
        parsing.push(file.recycle_parsing.clone());
        pre_flags = file.pre_flags;
        post_hr = file.post_hr;
    }
    Ok(RecycleProof { token, parsing, pre_flags, post_hr })
}

fn target_for(library: &pickpick_platform::ScannedLibrary, name: &str) -> Result<ProtectTarget, String> {
    let source = library.sources.iter().find(|source| source.relative_name == name).ok_or_else(|| format!("扫描没有看到 {name}"))?;
    let file = library
        .manifest
        .photos
        .iter()
        .flat_map(|photo| photo.files.iter())
        .find(|file| file.relative_name == name)
        .ok_or_else(|| format!("没有 {name} 的路径"))?;
    let photo = library.manifest.photos.iter().find(|photo| photo.files.iter().any(|file| file.relative_name == name)).ok_or_else(|| format!("没有 {name} 的照片"))?;
    Ok(ProtectTarget {
        photo_id: photo.id.clone(),
        display_name: photo.display_name.clone(),
        relative_name: name.to_string(),
        original_path: file.path.clone(),
        identity: source.identity,
        byte_size: source.byte_size,
        modified: source.modified,
        changed: source.changed,
        content_version: source.content_version,
    })
}

fn expect_batch_stops(root: &Path, stamp: u128) -> Result<(), String> {
    let dir = root.join(format!("batch-{stamp}"));
    fs::create_dir(&dir).map_err(|error| format!("无法创建整批预检目录：{error}"))?;
    assert_inside(&dir, root)?;
    let first = b"pickpick-drill-first-v1\n";
    let second = b"pickpick-drill-second-v1\n";
    let donor = b"pickpick-drill-donor-v1\n";
    write_copy(&dir, "first.JPG", first)?;
    write_copy(&dir, "second.JPG", second)?;
    write_copy(&dir, "donor.JPG", donor)?;
    let library = scan_directory(&dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let targets = vec![target_for(&library, "first.JPG")?, target_for(&library, "second.JPG")?];
    fs::rename(dir.join("second.JPG"), dir.join("second-aside.JPG")).map_err(|error| format!("无法换走第二项：{error}"))?;
    fs::hard_link(dir.join("donor.JPG"), dir.join("second.JPG")).map_err(|error| format!("无法把第二项换成硬链接：{error}"))?;
    let report = run(
        &ProtectRequest {
            token: new_token()?,
            library_id: library.manifest.library_id.clone(),
            day_key: "drill".to_string(),
            root: library.root.clone(),
            targets,
        },
        StopAfter::RunToEnd,
    );
    if report.disk_changed || report.files.iter().any(|file| matches!(file.stage.as_str(), "copied" | "recycled" | "staged" | "intent")) {
        return Err(format!("第2项已变成硬链接时第1项不应移动：{}", report.notice));
    }
    if !report.notice.contains("整批未移动") {
        return Err(format!("整批预检没有拒绝：{}", report.notice));
    }
    expect_bytes(&dir.join("first.JPG"), first)?;
    expect_bytes(&dir.join("second-aside.JPG"), second)?;
    expect_bytes(&dir.join("donor.JPG"), donor)?;
    println!("整批预检已拒绝：{}", report.notice);
    Ok(())
}

fn expect_crash_before_journal(root: &Path, stamp: u128) -> Result<(), String> {
    let dir = root.join(format!("crash-{stamp}"));
    fs::create_dir(&dir).map_err(|error| format!("无法创建中断目录：{error}"))?;
    assert_inside(&dir, root)?;
    let bytes = b"pickpick-drill-late-v1\n";
    write_copy(&dir, "late.JPG", bytes)?;
    let library = scan_directory(&dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let report = run(
        &ProtectRequest {
            token: new_token()?,
            library_id: library.manifest.library_id.clone(),
            day_key: "drill".to_string(),
            root: library.root.clone(),
            targets: vec![target_for(&library, "late.JPG")?],
        },
        StopAfter::BeforeOriginalRename,
    );
    let file = report.files.iter().find(|file| file.relative_name == "late.JPG").ok_or_else(|| "没有 late.JPG 的中断结果".to_string())?;
    if file.stage != "recycled" {
        return Err(format!("重命名前中断应停在回收后：{} {}", file.stage, file.note));
    }
    expect_bytes(&dir.join("late.JPG"), bytes)?;
    let staged = PathBuf::from(&file.restore_dir).join("late.JPG");
    fs::rename(dir.join("late.JPG"), &staged).map_err(|error| format!("无法模拟重命名后日志未更新：{error}"))?;
    let lines = reconcile_lines();
    if !lines.iter().any(|line| line.contains("late.JPG") && line.contains("recycled") && line.contains("可显式放回")) {
        return Err(format!("对账没有按实际位置认出中断原件：{lines:?}"));
    }
    let restored = restore_one(&report.operation_token, "late.JPG", StopAfter::RunToEnd);
    if restored.stage != "restored" {
        return Err(format!("显式放回应归位中断原件：{}", restored.note));
    }
    expect_bytes(&dir.join("late.JPG"), bytes)?;
    println!("重命名后日志未更新：{}", restored.note);
    Ok(())
}

fn expect_root_replaced(root: &Path, stamp: u128) -> Result<(), String> {
    let dir = root.join(format!("roots-{stamp}"));
    fs::create_dir(&dir).map_err(|error| format!("无法创建根替换目录：{error}"))?;
    assert_inside(&dir, root)?;
    let bytes = b"pickpick-drill-swap-v1\n";
    write_copy(&dir, "swap.JPG", bytes)?;
    let library = scan_directory(&dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let report = run(
        &ProtectRequest {
            token: new_token()?,
            library_id: library.manifest.library_id.clone(),
            day_key: "drill".to_string(),
            root: library.root.clone(),
            targets: vec![target_for(&library, "swap.JPG")?],
        },
        StopAfter::RunToEnd,
    );
    let file = report.files.iter().find(|file| file.relative_name == "swap.JPG").ok_or_else(|| "没有 swap.JPG 的结果".to_string())?;
    if file.stage != "staged" {
        return Err(format!("根替换前应已暂存：{} {}", file.stage, file.note));
    }
    let saved = root.join(format!("roots-saved-{stamp}"));
    fs::rename(&dir, &saved).map_err(|error| format!("无法挪走原根目录：{error}"))?;
    fs::create_dir(&dir).map_err(|error| format!("无法放上替换根目录：{error}"))?;
    let refused = restore_one(&report.operation_token, "swap.JPG", StopAfter::RunToEnd);
    if refused.stage == "restored" || !refused.note.contains("未放回") {
        return Err(format!("根目录替换后不应放回：{}", refused.note));
    }
    expect_bytes(&PathBuf::from(&file.staged_path), bytes)?;
    expect_absent(&dir.join("swap.JPG"))?;
    println!("根目录替换已拒绝：{}", refused.note);
    Ok(())
}

fn try_reparse(root: &Path, stamp: u128) -> Result<(), String> {
    let dir = root.join(format!("reparse-{stamp}"));
    fs::create_dir(&dir).map_err(|error| format!("无法创建重解析目录：{error}"))?;
    assert_inside(&dir, root)?;
    let target = dir.join("real.JPG");
    let link = dir.join("link.JPG");
    write_copy(&dir, "real.JPG", b"pickpick-drill-reparse-v1\n")?;
    if let Err(error) = std::os::windows::fs::symlink_file(&target, &link) {
        println!("重解析点未构造，该项未实测：{error}");
        return Ok(());
    }
    let scanned = match scan_directory(&dir, &ScanOptions::with_zone(ImportZone::capture())) {
        Ok(library) => library,
        Err(error) => {
            println!("重解析目录扫描被拒绝，未继续移动：{}", error.message);
            return Ok(());
        }
    };
    if scanned.sources.iter().all(|source| source.relative_name != "link.JPG") {
        println!("扫描没有纳入 link.JPG，重解析拒绝路径未从保护流程实测");
        expect_bytes(&target, b"pickpick-drill-reparse-v1\n")?;
        return Ok(());
    }
    let report = run(
        &ProtectRequest {
            token: new_token()?,
            library_id: scanned.manifest.library_id.clone(),
            day_key: "drill".to_string(),
            root: scanned.root.clone(),
            targets: vec![target_for(&scanned, "link.JPG")?],
        },
        StopAfter::RunToEnd,
    );
    if report.files.iter().any(|file| file.stage == "staged" || file.stage == "recycled") {
        return Err(format!("重解析点不应回收：{}", report.notice));
    }
    expect_bytes(&target, b"pickpick-drill-reparse-v1\n")?;
    println!("重解析已拒绝：{}", report.notice);
    Ok(())
}

fn drill_root() -> Result<PathBuf, String> {
    let repo = fs::canonicalize(Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../.."))
        .map_err(|e| e.to_string())?;
    let temp = repo.join(".tmp");
    let root = temp.join("trashDrill");
    for path in [&temp, &root] {
        if let Err(error) = fs::create_dir(path) {
            if error.kind() != std::io::ErrorKind::AlreadyExists { return Err(error.to_string()); }
        }
        assert_inside(path, path.parent().unwrap())?;
    }
    Ok(root)
}

fn assert_inside(path: &Path, root: &Path) -> Result<(), String> {
    let canon = fs::canonicalize(path).map_err(|e| e.to_string())?;
    let metadata = fs::symlink_metadata(path).map_err(|e| e.to_string())?;
    if canon != path || canon.parent() != Some(root) || metadata.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
        return Err(format!("拒绝操作验收边界之外的路径：{}", canon.display()));
    }
    Ok(())
}

fn write_copy(dir: &Path, name: &str, bytes: &[u8]) -> Result<(), String> {
    let path = dir.join(name);
    fs::File::create_new(&path).and_then(|mut file| file.write_all(bytes)).map_err(|error| format!("无法写入 {}：{error}", path.display()))
}

fn expect_bytes(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let found = fs::read(path).map_err(|error| format!("无法读取 {}：{error}", path.display()))?;
    if found != bytes {
        return Err(format!("{} 的字节变了", path.display()));
    }
    Ok(())
}

fn expect_absent(path: &Path) -> Result<(), String> {
    if path.exists() {
        Err(format!("{} 仍在原路径", path.display()))
    } else {
        Ok(())
    }
}

fn hash_file(path: &Path) -> Result<String, String> {
    let bytes = fs::read(path).map_err(|error| format!("无法读取 {}：{error}", path.display()))?;
    Ok(hex(&Sha256::digest(bytes)))
}

fn expect_hash(path: &Path, expected: &str) -> Result<(), String> {
    let found = hash_file(path)?;
    if found != expected {
        return Err(format!("{} 的哈希变了", path.display()));
    }
    Ok(())
}

fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut text = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        text.push(DIGITS[(byte >> 4) as usize] as char);
        text.push(DIGITS[(byte & 0xf) as usize] as char);
    }
    text
}

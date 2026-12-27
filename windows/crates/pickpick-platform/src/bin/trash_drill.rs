// version: 1.0
// author: wilbur
// decription: 只在 trash-drill 副本上验收回收站移入和放回

//! 检查程序只创建并操作 `C:\Users\wilbur\Documents\third_party\trash-drill` 里的新副本。
//! 不删除、不覆盖这个目录以外的任何文件。

use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use pickpick_core::TrashFileStatus;
use pickpick_platform::{
    execute_recycle, probe_trash_child, refresh_directory, scan_directory, shell_delete_flags, shell_restore_recorded,
    ImportZone, ScanOptions, TrashRoot,
};
use pickpick_rules::{FOF_ALLOWUNDO, FOF_NOCONFIRMATION, FOF_SILENT};
use sha2::{Digest, Sha256};

const DRILL_ROOT: &str = r"C:\Users\wilbur\Documents\third_party\trash-drill";

fn main() {
    if let Err(message) = run() {
        eprintln!("未通过：{message}");
        std::process::exit(1);
    }
    println!("全部通过");
}

fn run() -> Result<(), String> {
    let flags = shell_delete_flags();
    if flags != (FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT) {
        return Err(format!("DeleteItem 标志不是三位组合：{flags:#x}"));
    }
    let root = drill_root()?;
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|error| error.to_string())?.as_millis();
    let run_dir = root.join(format!("run-{}-{stamp}", std::process::id()));
    fs::create_dir(&run_dir).map_err(|error| format!("无法创建副本目录：{error}"))?;
    assert_inside(&run_dir, &root)?;
    println!("只操作 {}", run_dir.display());

    let pair_jpg = b"pickpick-drill-jpg-v1\n";
    let pair_rw2 = b"pickpick-drill-rw2-v1\n";
    let keep = b"pickpick-drill-keep-v1\n";
    let busy = b"pickpick-drill-busy-v1\n";
    let untouched = b"pickpick-drill-untouched-v1\n";
    write_copy(&run_dir, "pair.JPG", pair_jpg)?;
    write_copy(&run_dir, "pair.RW2", pair_rw2)?;
    write_copy(&run_dir, "keep.JPG", keep)?;
    write_copy(&run_dir, "busy.JPG", busy)?;
    write_copy(&run_dir, "untouched.txt", untouched)?;
    let keep_hash = hash_file(&run_dir.join("keep.JPG"))?;
    let untouched_hash = hash_file(&run_dir.join("untouched.txt"))?;

    let library = scan_directory(&run_dir, &ScanOptions::with_zone(ImportZone::capture())).map_err(|error| error.message)?;
    let current = refresh_directory(&library.root.open_path).map_err(|error| error.message)?;
    let mut targets = Vec::new();
    let mut observed = Vec::new();
    for name in ["pair.JPG", "pair.RW2"] {
        let source = library
            .sources
            .iter()
            .find(|source| source.relative_name == name)
            .ok_or_else(|| format!("扫描没有看到 {name}"))?;
        let photo = library
            .manifest
            .photos
            .iter()
            .find(|photo| photo.files.iter().any(|file| file.relative_name == name))
            .ok_or_else(|| format!("没有配对到 {name}"))?;
        assert_inside(Path::new(&photo.files.iter().find(|file| file.relative_name == name).unwrap().path), &root)?;
        targets.push(pickpick_platform::TrashTarget {
            photo_id: photo.id.clone(),
            display_name: photo.display_name.clone(),
            relative_name: name.to_string(),
            path: source_path(&library, name)?,
            identity: source.identity,
            byte_size: source.byte_size,
            modified: source.modified,
            changed: source.changed,
            checked: true,
            still_deleted: true,
            liked: false,
        });
        observed.push(probe_trash_child(&library.root, name).map_err(|error| error.message)?);
    }
    let execution = execute_recycle(
        &TrashRoot {
            identity: library.root.identity(),
        },
        &targets,
        &current.identity(),
        &observed,
        pickpick_platform::shell_recycle_move,
    );
    if execution.flags != flags {
        return Err(format!("执行结果里的标志是 {:#x}", execution.flags));
    }
    if execution.preflight_failure.is_some() {
        return Err(execution.preflight_failure.unwrap());
    }
    if execution.moved_relative_names != ["pair.JPG", "pair.RW2"] {
        return Err(format!("移入名单不对：{:?}", execution.moved_relative_names));
    }
    for file in &execution.files {
        let TrashFileStatus::Moved { result_path: Some(recycle), .. } = &file.status else {
            return Err(format!("{} 没有记下回收站项：{:?}", file.relative_name, file.status));
        };
        if recycle.is_empty() {
            return Err(format!("{} 的回收站路径是空的", file.relative_name));
        }
        if run_dir.join(&file.relative_name).exists() {
            return Err(format!("{} 仍在原路径", file.relative_name));
        }
    }
    expect_hash(&run_dir.join("keep.JPG"), &keep_hash)?;
    expect_hash(&run_dir.join("untouched.txt"), &untouched_hash)?;

    for file in &execution.files {
        let TrashFileStatus::Moved { result_path: Some(recycle), .. } = &file.status else {
            return Err("放回前丢失回收站记录".to_string());
        };
        assert_inside(Path::new(&file.original_path), &root)?;
        let status = shell_restore_recorded(&file.relative_name, &file.original_path, Some(recycle));
        if !status.is_restored() {
            return Err(format!("放回 {} 失败：{status:?}", file.relative_name));
        }
    }
    expect_bytes(&run_dir.join("pair.JPG"), pair_jpg)?;
    expect_bytes(&run_dir.join("pair.RW2"), pair_rw2)?;
    expect_hash(&run_dir.join("keep.JPG"), &keep_hash)?;
    expect_hash(&run_dir.join("untouched.txt"), &untouched_hash)?;

    let busy_source = library
        .sources
        .iter()
        .find(|source| source.relative_name == "busy.JPG")
        .ok_or("扫描没有看到 busy.JPG")?;
    let busy_path = source_path(&library, "busy.JPG")?;
    assert_inside(Path::new(&busy_path), &root)?;
    let busy_target = [pickpick_platform::TrashTarget {
        photo_id: "busy".to_string(),
        display_name: "busy.JPG".to_string(),
        relative_name: "busy.JPG".to_string(),
        path: busy_path.clone(),
        identity: busy_source.identity,
        byte_size: busy_source.byte_size,
        modified: busy_source.modified,
        changed: busy_source.changed,
        checked: true,
        still_deleted: true,
        liked: false,
    }];
    let busy_observed = [probe_trash_child(&library.root, "busy.JPG").map_err(|error| error.message)?];
    let busy_root = refresh_directory(&library.root.open_path).map_err(|error| error.message)?;
    let busy_execution = execute_recycle(
        &TrashRoot {
            identity: library.root.identity(),
        },
        &busy_target,
        &busy_root.identity(),
        &busy_observed,
        pickpick_platform::shell_recycle_move,
    );
    let recycle = match &busy_execution.files.first().map(|file| &file.status) {
        Some(TrashFileStatus::Moved { result_path: Some(path), .. }) => path.clone(),
        other => return Err(format!("busy.JPG 没有记下回收站项：{other:?}")),
    };
    let occupant = b"pickpick-drill-occupant-v1\n";
    write_copy(&run_dir, "busy.JPG", occupant)?;
    let occupied = shell_restore_recorded("busy.JPG", &busy_path, Some(&recycle));
    let message = match occupied {
        pickpick_core::TrashRestoreFileStatus::Failed { message } => message,
        other => return Err(format!("原路径被占用时不应放回：{other:?}")),
    };
    if !message.contains("未覆盖") {
        return Err(format!("占用失败文案不对：{message}"));
    }
    expect_bytes(&run_dir.join("busy.JPG"), occupant)?;
    let held = run_dir.join("busy-held.JPG");
    fs::rename(run_dir.join("busy.JPG"), &held).map_err(|error| format!("无法挪开占用文件：{error}"))?;
    let restored = shell_restore_recorded("busy.JPG", &busy_path, Some(&recycle));
    if !restored.is_restored() {
        return Err(format!("挪开占用文件后放回应成功：{restored:?}"));
    }
    expect_bytes(&run_dir.join("busy.JPG"), busy)?;
    expect_bytes(&held, occupant)?;
    expect_hash(&run_dir.join("keep.JPG"), &keep_hash)?;
    expect_hash(&run_dir.join("untouched.txt"), &untouched_hash)?;
    Ok(())
}

fn source_path(library: &pickpick_platform::ScannedLibrary, name: &str) -> Result<String, String> {
    library
        .manifest
        .photos
        .iter()
        .flat_map(|photo| photo.files.iter())
        .find(|file| file.relative_name == name)
        .map(|file| file.path.clone())
        .ok_or_else(|| format!("没有 {name} 的路径"))
}

fn drill_root() -> Result<PathBuf, String> {
    let root = PathBuf::from(DRILL_ROOT);
    fs::create_dir_all(&root).map_err(|error| format!("无法创建 trash-drill：{error}"))?;
    let canon = fs::canonicalize(&root).map_err(|error| format!("无法解析 trash-drill：{error}"))?;
    let text = canon.display().to_string().replace('/', "\\").to_ascii_lowercase();
    if !text.contains("\\third_party\\trash-drill") {
        return Err(format!("trash-drill 解析到了目录外：{}", canon.display()));
    }
    Ok(canon)
}

fn assert_inside(path: &Path, root: &Path) -> Result<(), String> {
    let check = if path.exists() {
        path.to_path_buf()
    } else {
        path.parent().unwrap_or(path).to_path_buf()
    };
    let canon = fs::canonicalize(&check).map_err(|error| format!("无法解析 {}：{error}", check.display()))?;
    let root = fs::canonicalize(root).map_err(|error| error.to_string())?;
    if !canon.starts_with(&root) {
        return Err(format!("拒绝操作 trash-drill 之外的路径：{}", canon.display()));
    }
    Ok(())
}

fn write_copy(dir: &Path, name: &str, bytes: &[u8]) -> Result<(), String> {
    let path = dir.join(name);
    fs::write(&path, bytes).map_err(|error| format!("无法写入 {}：{error}", path.display()))
}

fn expect_bytes(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let found = fs::read(path).map_err(|error| format!("无法读取 {}：{error}", path.display()))?;
    if found != bytes {
        return Err(format!("{} 的字节变了", path.display()));
    }
    Ok(())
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

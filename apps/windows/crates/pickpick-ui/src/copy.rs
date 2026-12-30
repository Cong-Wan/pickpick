// version: 1.0
// author: wilbur
// decription: 从 Mac 界面摘来的中文文案

//! 句子保持 Mac 界面的说法。快捷键说明里把 ⌘ 写成 Ctrl，这是方案规定的替换。
//! “尚未进行相似度分析”只给按日检查路径，不出现在示例预置分组上。

pub const APP_NAME: &str = "pickpick";
static APP_VERSION: std::sync::OnceLock<&'static str> = std::sync::OnceLock::new();

pub fn set_version(version: &'static str) { let _ = APP_VERSION.set(version); }

pub fn version() -> String { format!("版本 {}", APP_VERSION.get().copied().unwrap_or(env!("CARGO_PKG_VERSION"))) }
pub const DROP_TITLE: &str = "将照片文件夹拖到这里";
pub const DROP_DETAIL: &str = "支持 JPG、PNG、CR2、RW2；同名 JPG 与 RAW 自动配对";
pub const CHOOSE_FOLDER: &str = "选择文件夹";
pub const SHORTCUTS: &str = "快捷键";
pub const SHORTCUTS_TITLE: &str = "快捷键与手势";
pub const SAFETY_CONFIRMED: &str = "本地处理 · 标记不移动原片 · 确认后回收副本、保护原件";
pub const SAFETY_SAMPLE: &str = "示例照片仅供挑选";
pub const SAMPLE_MARK_ONLY: &str = "示例图库只演示待删除标记，不会移动文件";
pub const SAMPLE_TRASH_DISABLED: &str = "示例图库只演示待删除标记，禁用实际移入废纸篓操作";
pub const SAMPLE_GROUPING: &str = "示例图库，使用预置分组";
pub const NOT_ANALYZED: &str = "尚未进行相似度分析";
pub const UNKNOWN_DAY_PICK: &str = "日期未知，仅逐张挑选";
pub const UNKNOWN_DAY: &str = "日期未知";
pub const MODE_TITLE: &str = "选择打开方式";
pub const PREVIEW_TITLE: &str = "预览照片";
pub const PREVIEW_DETAIL: &str = "浏览文件夹中的照片，可标记喜欢，不会移动原片";
pub const PICK_TITLE: &str = "挑选照片";
pub const PICK_DETAIL: &str = "按拍摄日期分组，逐张挑选或对比相似照片";
pub const MODE_NOTE: &str = "仅在当前图库中记录选择，接受新图库或退出应用后重置。";
pub const ANALYSIS_TITLE: &str = "正在分析照片";
pub const CANCEL_ANALYSIS: &str = "取消分析";
pub const ANALYSIS_FAILED: &str = "分析失败";
pub const BACK: &str = "返回";
pub const RETRY: &str = "重试";
pub const REIMPORT: &str = "重新导入";
pub const RETURN_HOME: &str = "返回首页";
pub const RETURN_GROUPS: &str = "返回分组";
pub const MARK_DELETE: &str = "标记待删除";
pub const LIKE_AND_KEEP: &str = "喜欢并保留";
pub const KEEP: &str = "保留";
pub const KEEP_LEFT: &str = "保留左侧";
pub const KEEP_RIGHT: &str = "保留右侧";
pub const KEEP_BOTH: &str = "两张都保留";
pub const DELETE_BOTH: &str = "两张都标记待删除";
pub const MARK_DOES_NOT_MOVE: &str = "只标记待删除，不会移动或修改原片";
pub const TEMPLATE_TITLE: &str = "选择模板照片";
pub const TEMPLATE_DETAIL: &str = "两张都会保留，请选一张作为本组的模板。";
pub const BUFFER_DONE: &str = "本组已选完";
pub const BUFFER_HINT: &str = "撤回，点击空白处或按其他键返回分组";
pub const AUTO_KEPT_PREFIX: &str = "已自动保留最后一张";
pub const FAVORITES_EMPTY: &str = "还没有喜欢的照片";
pub const SHOW_ALL: &str = "查看全部照片";
pub const TRASH_TITLE: &str = "待删除照片清单";
pub const TRASH_RULE: &str =
    "只列当前日期已标记待删除的照片；JPG 与 RAW 成对选择、整体移入，使用清单中的配对关系。";
pub const TRASH_EMPTY: &str = "当前日期没有可移入废纸篓的待删除照片。";
pub const TRASH_CONFLICT: &str = "喜欢 + 待删除";
pub const TRASH_RESIDUAL: &str = "配对仅剩一个文件，待核对";
pub const TRASH_CLEAR: &str = "取消删除标记";
pub const TRASH_CONFIRM_TITLE: &str = "确认移入废纸篓";
pub const TRASH_CONFIRM_NOTE: &str =
    "只会把同卷副本送进系统回收站，核实后再把原件放进保护目录。应用放回使用这份暂存原件，不消耗回收站副本。系统还原只回到副本工作目录。清空回收站不会删除保护目录里的原件。";
pub const TRASH_RESULT_TITLE: &str = "移入废纸篓结果";
pub const TRASH_NOTHING_MOVED: &str = "未移动任何文件；原图库清单、缓存与选片历史保持不变。";
pub const TRASH_NONE_MOVED: &str = "没有文件被移入废纸篓";
pub const TRASH_RESTORE: &str = "放回原处";
pub const TRASH_DONE: &str = "完成";
pub const TRASH_PROGRESS: &str = "正在移入废纸篓";
pub const RAW_DEVELOP_FAILED: &str = "无法显影此 RAW 原图";
pub const JPG_MISSING: &str = "缺少 JPG 原文件，无法读取原图";
pub const DROP_ONE: &str = "请一次拖入一个照片文件夹";
pub const DROP_FOLDER: &str = "请拖入照片文件夹";
pub const DROP_UNREADABLE: &str = "无法读取文件夹，请点击“选择文件夹”重试";
pub const DROP_EMPTY: &str = "该文件夹中没有可用的照片";
pub const HELP_CASE: &str =
    "Windows 上用 Ctrl 代替 ⌘。Delete 与 Backspace 都只标记待删除，确认前不删除文件。配对名按 ASCII 小写折叠；照片标识的长度前缀是小端。";
pub const HELP_GESTURE: &str =
    "手势方向按 macOS 自然滚动设置；双指双击不可用时可用空格或鼠标双击。弹窗期间输入只作用于当前弹窗。";
pub const DATES: &str = "拍摄日期";
pub const NORMAL_PHOTOS: &str = "正常照片";
pub const SIMILAR_PHOTOS: &str = "相似照片";
pub const FIT: &str = "适应";
pub const CLOSE: &str = "关闭";
pub const CANCEL: &str = "取消";

pub fn resume_title(name: &str) -> String {
    format!("返回 {name}")
}

pub fn photo_count(count: usize) -> String {
    format!("{count} 张照片")
}

pub fn selected_trash(photos: usize, files: usize) -> String {
    format!("已选 {photos} 张照片，共 {files} 个文件")
}

pub fn move_files(files: usize) -> String {
    format!("将 {files} 个文件移入废纸篓")
}

pub fn day_heading(day_key: &str) -> String {
    if day_key.is_empty() {
        return UNKNOWN_DAY.to_string();
    }
    let mut parts = day_key.split('-');
    let Some(year) = parts.next() else {
        return day_key.to_string();
    };
    let Some(month) = parts.next() else {
        return day_key.to_string();
    };
    let Some(day) = parts.next() else {
        return day_key.to_string();
    };
    if month.len() != 2 || day.len() != 2 || year.len() != 4 {
        return day_key.to_string();
    }
    format!("{year} 年 {month} 月 {day} 日")
}

pub fn grouping_note(sample: bool, date_only: bool, day_key: &str) -> &'static str {
    if sample {
        SAMPLE_GROUPING
    } else if day_key.is_empty() {
        UNKNOWN_DAY_PICK
    } else if date_only {
        NOT_ANALYZED
    } else {
        "相似度分析已完成"
    }
}

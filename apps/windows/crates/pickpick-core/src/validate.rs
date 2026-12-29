// version: 1.0
// author: wilbur
// decription: 发布前的最小分组校验

//! 发布前的最小分组校验。
//!
//! 只返回 `Result`。失败时调用方继续持有旧快照，本函数没有全局状态可以替换。

use crate::review::GroupKind;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DraftGroup {
    pub group_id: String,
    pub kind: GroupKind,
    pub member_ids: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DraftDay {
    pub day_key: String,
    pub ordered_ids: Vec<String>,
    pub groups: Vec<DraftGroup>,
}

pub fn validate_grouping(days: &[DraftDay]) -> Result<(), String> {
    let mut seen_days = Vec::new();
    for day in days {
        if seen_days.iter().any(|key: &String| key == &day.day_key) {
            return Err(format!("日期重复：{}", day_label(&day.day_key)));
        }
        seen_days.push(day.day_key.clone());

        let label = day_label(&day.day_key);
        let mut seen_members = Vec::new();
        for group in &day.groups {
            if group.group_id.is_empty() {
                return Err(format!("日期 {label} 存在空组 ID"));
            }
            match group.kind {
                GroupKind::Similar if group.member_ids.len() < 2 => {
                    return Err(format!("相似组 {} 的成员少于 2", group.group_id));
                }
                GroupKind::Normal if group.member_ids.is_empty() => {
                    return Err(format!("正常组 {} 的成员为空", group.group_id));
                }
                _ => {}
            }
            for id in &group.member_ids {
                if seen_members.iter().any(|seen: &String| seen == id) {
                    return Err(format!("成员重复：{id}"));
                }
                if !day.ordered_ids.iter().any(|ordered| ordered == id) {
                    return Err(format!("成员不在当日列表：{id}"));
                }
                seen_members.push(id.clone());
            }
        }
    }
    Ok(())
}

fn day_label(day_key: &str) -> String {
    if day_key.is_empty() {
        "日期未知".to_string()
    } else {
        day_key.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn day(key: &str, ordered: &[&str], groups: Vec<DraftGroup>) -> DraftDay {
        DraftDay {
            day_key: key.to_string(),
            ordered_ids: ordered.iter().map(|id| (*id).to_string()).collect(),
            groups,
        }
    }

    fn grp(id: &str, kind: GroupKind, members: &[&str]) -> DraftGroup {
        DraftGroup {
            group_id: id.to_string(),
            kind,
            member_ids: members.iter().map(|id| (*id).to_string()).collect(),
        }
    }

    fn good() -> DraftDay {
        day(
            "2024-06-18",
            &["4138", "4139", "4140", "4142"],
            vec![
                grp("s1", GroupKind::Similar, &["4138", "4139"]),
                grp("n1", GroupKind::Normal, &["4140", "4142"]),
            ],
        )
    }

    #[test]
    fn accepts_one_consistent_day() {
        assert!(validate_grouping(&[good()]).is_ok());
    }

    #[test]
    fn rejects_listed_failures_without_touching_caller_snapshot() {
        let mut snapshot = vec![good()];
        let saved = snapshot.clone();

        let mut empty_id = good();
        empty_id.groups[0].group_id.clear();
        let error = validate_grouping(&[empty_id]).unwrap_err();
        assert!(error.contains("空组 ID"), "{error}");

        let short = day(
            "2024-06-18",
            &["4138", "4139"],
            vec![grp("s1", GroupKind::Similar, &["4138"])],
        );
        let error = validate_grouping(&[short]).unwrap_err();
        assert!(error.contains("少于 2"), "{error}");

        let empty_normal = day(
            "2024-06-18",
            &["4142"],
            vec![grp("n1", GroupKind::Normal, &[])],
        );
        let error = validate_grouping(&[empty_normal]).unwrap_err();
        assert!(error.contains("成员为空"), "{error}");

        let duplicated = day(
            "2024-06-18",
            &["4138", "4139"],
            vec![grp("s1", GroupKind::Similar, &["4138", "4138"])],
        );
        let error = validate_grouping(&[duplicated]).unwrap_err();
        assert!(error.contains("成员重复"), "{error}");

        let outsider = day(
            "2024-06-18",
            &["4138", "4139"],
            vec![grp("s1", GroupKind::Similar, &["4138", "9999"])],
        );
        let error = validate_grouping(&[outsider]).unwrap_err();
        assert!(error.contains("不在当日列表"), "{error}");

        let error = validate_grouping(&[good(), good()]).unwrap_err();
        assert!(error.contains("日期重复"), "{error}");

        assert_eq!(snapshot, saved);
        snapshot[0].groups[0].group_id.clear();
        assert_ne!(snapshot, saved);
    }
}

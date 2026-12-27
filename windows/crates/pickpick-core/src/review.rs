// version: 1.0
// author: wilbur
// decription: 组内决策事务、撤回与自动保留

//! 组内决策事务。语义对齐 `reviewEngine.swift` 的 `apply` / `undo` / `toggleLike`。
//!
//! 非显而易见的点，都按 Swift 而不是按“看起来合理”：
//! - 相似组只有在一次左右决策之后恰好剩一张时，才在同一事务里 `auto_kept` 并覆盖模板。
//!   队首开始时就已经只剩一张，走正常组的单张分支，不自动保留。
//! - 这次决策把队列清空时，模板改回事务开始前的值。
//! - 删除类编辑把 `liked` 写成 false，但不增加 `like_revision`。
//!   撤回只在修订号仍等于该步记录值时恢复喜欢。
//! - `keep` / `keep_both` 的喜欢参数是“不改”，原有喜欢留下来。
//! - 待选多于两张时，`keep_both` 没有合法模板就不写历史。模板弹窗本身不进 `ReviewBook`。
//! - `clear_delete_mark` 只把 `deleted` 改回 `pending`，不改喜欢，也不增加 `like_revision`。
//! - 撤回时若喜欢修订号已经变过，不把喜欢打回去。

use std::collections::BTreeMap;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum Disposition {
    #[default]
    Pending,
    Kept,
    Deleted,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GroupKind {
    Normal,
    Similar,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    Delete,
    LikeAndKeep,
    Keep,
    KeepLeft,
    KeepRight,
    KeepBoth,
    DeleteBoth,
}

/// 单侧删除按钮等于保留另一侧。`0` 是左侧。
pub fn decision_for_side_delete(side: usize) -> Option<Decision> {
    match side {
        0 => Some(Decision::KeepRight),
        1 => Some(Decision::KeepLeft),
        _ => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct PhotoReviewState {
    pub disposition: Disposition,
    pub liked: bool,
    pub like_revision: u64,
    pub rotation: i32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewChange {
    pub photo_id: String,
    pub previous: PhotoReviewState,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewStep {
    pub changes: Vec<ReviewChange>,
    pub previous_template_id: Option<String>,
    pub auto_kept: Option<String>,
}

/// 与 `showsAutoKeepNotice` 相同：本步自动保留，且实际改了三张。
pub fn show_auto_kept_hint(auto_kept: &Option<String>, change_count: usize) -> bool {
    auto_kept.is_some() && change_count == 3
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct GroupReviewState {
    pub template_photo_id: Option<String>,
    pub rotation: i32,
    pub history: Vec<ReviewStep>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ReviewGroup {
    pub id: String,
    pub kind: GroupKind,
    pub member_ids: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub struct ReviewCounts {
    pub total: usize,
    pub kept: usize,
    pub liked: usize,
    pub deleted: usize,
}

impl ReviewCounts {
    pub fn processed(self) -> usize {
        self.kept + self.deleted
    }

    pub fn pending(self) -> usize {
        self.total.saturating_sub(self.processed())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ReviewBook {
    photos: BTreeMap<String, PhotoReviewState>,
    groups: BTreeMap<String, GroupReviewState>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KeepBothPrompt {
    pub group_id: String,
    pub left: String,
    pub right: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApplyOutcome {
    pub auto_kept: Option<String>,
    pub template_photo_id: Option<String>,
    pub processed: usize,
    pub show_auto_kept_hint: bool,
}

struct PhotoEdit {
    id: String,
    disposition: Disposition,
    like: Option<bool>,
}

impl ReviewBook {
    pub fn photo(&self, photo_id: &str) -> PhotoReviewState {
        self.photos.get(photo_id).copied().unwrap_or_default()
    }

    pub fn group_review(&self, group_id: &str) -> GroupReviewState {
        self.groups.get(group_id).cloned().unwrap_or_default()
    }

    pub fn pending(&self, group: &ReviewGroup) -> Vec<String> {
        group
            .member_ids
            .iter()
            .filter(|id| self.photo(id).disposition == Disposition::Pending)
            .cloned()
            .collect()
    }

    pub fn counts(&self, photo_ids: &[String]) -> ReviewCounts {
        let mut counts = ReviewCounts::default();
        for id in photo_ids {
            counts.total += 1;
            let value = self.photo(id);
            if value.liked {
                counts.liked += 1;
            }
            match value.disposition {
                Disposition::Kept => counts.kept += 1,
                Disposition::Deleted => counts.deleted += 1,
                Disposition::Pending => {}
            }
        }
        counts
    }

    pub fn toggle_like(&mut self, photo_id: &str) {
        let mut state = self.photo(photo_id);
        state.liked = !state.liked;
        state.like_revision += 1;
        self.photos.insert(photo_id.to_string(), state);
    }

    /// 待选超过两张时，两张都保留必须先拿到这个提示。不写队列、模板和历史。
    pub fn begin_keep_both(&self, group: &ReviewGroup) -> Option<KeepBothPrompt> {
        if group.kind != GroupKind::Similar {
            return None;
        }
        let queue = self.pending(group);
        if queue.len() <= 2 {
            return None;
        }
        Some(KeepBothPrompt {
            group_id: group.id.clone(),
            left: queue[0].clone(),
            right: queue[1].clone(),
        })
    }

    /// 取消模板选择。弹窗不在事务本子里，所以这里什么都不改。
    pub fn cancel_keep_both(&mut self, _prompt: &KeepBothPrompt) {}

    pub fn confirm_keep_both(
        &mut self,
        group: &ReviewGroup,
        prompt: &KeepBothPrompt,
        template_photo_id: &str,
    ) -> Option<ApplyOutcome> {
        if group.kind != GroupKind::Similar || prompt.group_id != group.id {
            return None;
        }
        let queue = self.pending(group);
        if queue.len() <= 2 || queue[0] != prompt.left || queue[1] != prompt.right {
            return None;
        }
        if template_photo_id != prompt.left && template_photo_id != prompt.right {
            return None;
        }
        self.apply_inner(Decision::KeepBoth, group, Some(template_photo_id))
    }

    /// 成功才改本子。失败时队列、模板、历史都保持原样。
    pub fn apply(&mut self, decision: Decision, group: &ReviewGroup) -> Option<ApplyOutcome> {
        self.apply_inner(decision, group, None)
    }

    /// 只撤回本组最后一步。空历史返回 false，本子不变。
    pub fn undo(&mut self, group: &ReviewGroup) -> bool {
        let changes = {
            let Some(state) = self.groups.get_mut(&group.id) else {
                return false;
            };
            let Some(step) = state.history.pop() else {
                return false;
            };
            state.template_photo_id = step.previous_template_id;
            step.changes
        };
        for change in changes {
            let mut current = self.photo(&change.photo_id);
            current.disposition = change.previous.disposition;
            if current.like_revision == change.previous.like_revision {
                current.liked = change.previous.liked;
            }
            self.photos.insert(change.photo_id, current);
        }
        true
    }

    fn apply_inner(
        &mut self,
        decision: Decision,
        group: &ReviewGroup,
        template_id: Option<&str>,
    ) -> Option<ApplyOutcome> {
        let queue = self.pending(group);
        if queue.is_empty() {
            return None;
        }
        let previous_template = self.group_review(&group.id).template_photo_id;
        let mut template = previous_template.clone();
        let mut auto_kept: Option<String> = None;
        let mut edits: Vec<PhotoEdit> = Vec::new();

        if group.kind == GroupKind::Similar && queue.len() >= 2 {
            let first = queue[0].clone();
            let second = queue[1].clone();
            match decision {
                Decision::KeepLeft => {
                    edits.push(PhotoEdit {
                        id: second,
                        disposition: Disposition::Deleted,
                        like: Some(false),
                    });
                }
                Decision::KeepRight => {
                    edits.push(PhotoEdit {
                        id: first,
                        disposition: Disposition::Deleted,
                        like: Some(false),
                    });
                }
                Decision::KeepBoth => {
                    if queue.len() > 2 {
                        let chosen = template_id?;
                        if chosen != first && chosen != second {
                            return None;
                        }
                        template = Some(chosen.to_string());
                    }
                    edits.push(PhotoEdit {
                        id: first,
                        disposition: Disposition::Kept,
                        like: None,
                    });
                    edits.push(PhotoEdit {
                        id: second,
                        disposition: Disposition::Kept,
                        like: None,
                    });
                }
                Decision::DeleteBoth => {
                    edits.push(PhotoEdit {
                        id: first,
                        disposition: Disposition::Deleted,
                        like: Some(false),
                    });
                    edits.push(PhotoEdit {
                        id: second,
                        disposition: Disposition::Deleted,
                        like: Some(false),
                    });
                }
                Decision::Delete | Decision::LikeAndKeep | Decision::Keep => return None,
            }
            let remaining: Vec<String> = queue
                .into_iter()
                .filter(|id| edits.iter().all(|edit| edit.id != *id))
                .collect();
            if remaining.len() == 1 {
                let id = remaining[0].clone();
                auto_kept = Some(id.clone());
                template = Some(id.clone());
                edits.push(PhotoEdit {
                    id,
                    disposition: Disposition::Kept,
                    like: None,
                });
            } else if remaining.is_empty() {
                template = previous_template.clone();
            }
        } else {
            match decision {
                Decision::Delete => edits.push(PhotoEdit {
                    id: queue[0].clone(),
                    disposition: Disposition::Deleted,
                    like: Some(false),
                }),
                Decision::LikeAndKeep => edits.push(PhotoEdit {
                    id: queue[0].clone(),
                    disposition: Disposition::Kept,
                    like: Some(true),
                }),
                Decision::Keep => edits.push(PhotoEdit {
                    id: queue[0].clone(),
                    disposition: Disposition::Kept,
                    like: None,
                }),
                Decision::KeepLeft | Decision::KeepRight | Decision::KeepBoth | Decision::DeleteBoth => {
                    return None;
                }
            }
        }

        let mut new_states: Vec<(String, PhotoReviewState)> = Vec::with_capacity(edits.len());
        for edit in &edits {
            let mut state = self.photo(&edit.id);
            state.disposition = edit.disposition;
            if let Some(liked) = edit.like {
                state.liked = liked;
            }
            new_states.push((edit.id.clone(), state));
        }

        let mut changes = Vec::new();
        for id in &group.member_ids {
            if let Some((_, state)) = new_states.iter().find(|(edit_id, _)| edit_id == id) {
                let previous = self.photo(id);
                if *state != previous {
                    changes.push(ReviewChange {
                        photo_id: id.clone(),
                        previous,
                    });
                }
            }
        }
        if changes.is_empty() {
            return None;
        }

        for change in &changes {
            let state = new_states
                .iter()
                .find(|(edit_id, _)| edit_id == &change.photo_id)
                .map(|(_, state)| *state)
                .expect("change comes from new_states");
            self.photos.insert(change.photo_id.clone(), state);
        }

        let processed = changes.len();
        let hint = show_auto_kept_hint(&auto_kept, processed);
        let outcome = ApplyOutcome {
            auto_kept: auto_kept.clone(),
            template_photo_id: template.clone(),
            processed,
            show_auto_kept_hint: hint,
        };
        let mut group_state = self.group_review(&group.id);
        group_state.template_photo_id = template;
        group_state.history.push(ReviewStep {
            changes,
            previous_template_id: previous_template,
            auto_kept,
        });
        self.groups.insert(group.id.clone(), group_state);
        Some(outcome)
    }

    /// 只取消删除标记。不是 `deleted` 时返回 false，本子不变。
    pub fn clear_delete_mark(&mut self, photo_id: &str) -> bool {
        let mut state = self.photo(photo_id);
        if state.disposition != Disposition::Deleted {
            return false;
        }
        state.disposition = Disposition::Pending;
        self.photos.insert(photo_id.to_string(), state);
        true
    }

    /// 按给出的顺序取消删除标记。喜欢和喜欢修订号保持原样。
    pub fn clear_selected_delete_marks(&mut self, photo_ids: &[String]) -> usize {
        let mut cleared = 0;
        for id in photo_ids {
            if self.clear_delete_mark(id) {
                cleared += 1;
            }
        }
        cleared
    }

    /// 没有写过的照片不算已有审核状态。缺省值不能拿来当旧状态。
    pub fn stored_photo(&self, photo_id: &str) -> Option<PhotoReviewState> {
        self.photos.get(photo_id).copied()
    }

    pub fn stored_group(&self, group_id: &str) -> Option<GroupReviewState> {
        self.groups.get(group_id).cloned()
    }

    /// 替换移入废纸篓或放回后的当前选片状态。不读磁盘。
    pub fn install_selection(
        &mut self,
        photos: Vec<(String, PhotoReviewState)>,
        groups: Vec<(String, GroupReviewState)>,
    ) {
        self.photos = photos.into_iter().collect();
        self.groups = groups.into_iter().collect();
    }

    pub fn preview_ids(&self, order: &[String], favorites_only: bool) -> Vec<String> {
        if !favorites_only {
            return order.to_vec();
        }
        order.iter().filter(|id| self.photo(id).liked).cloned().collect()
    }

    /// 新快照里还在、并且种类和成员都没变的组，保留模板和历史。
    /// 组没了就丢掉组状态。照片上的喜欢和删除标记不在这里清。
    pub fn reconcile(&mut self, old_groups: &[ReviewGroup], new_groups: &[ReviewGroup]) {
        let mut previous = BTreeMap::new();
        for group in old_groups {
            previous.insert(group.id.as_str(), group);
        }
        let mut groups = BTreeMap::new();
        for group in new_groups {
            let Some(mut state) = self.groups.get(&group.id).cloned() else {
                continue;
            };
            let same = previous.get(group.id.as_str()).is_some_and(|old| {
                old.kind == group.kind && old.member_ids == group.member_ids
            });
            if !same {
                state.template_photo_id = None;
                state.history.clear();
            }
            groups.insert(group.id.clone(), state);
        }
        self.groups = groups;
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Default)]
pub struct ViewerState {
    pub photo_id: Option<String>,
    pub index: Option<usize>,
    pub favorites_only: bool,
}

pub fn viewer_position(order: &[String], viewer: &ViewerState, book: &ReviewBook) -> Option<usize> {
    let ids = book.preview_ids(order, viewer.favorites_only);
    if let Some(id) = &viewer.photo_id {
        if let Some(index) = ids.iter().position(|item| item == id) {
            return Some(index);
        }
    }
    viewer.index
}

pub fn correct_viewer(
    order: &[String],
    viewer: &mut ViewerState,
    book: &ReviewBook,
    previous_index: Option<usize>,
) {
    let ids = book.preview_ids(order, viewer.favorites_only);
    if let Some(id) = viewer.photo_id.clone() {
        if let Some(index) = ids.iter().position(|item| item == &id) {
            viewer.photo_id = Some(id);
            viewer.index = Some(index);
            return;
        }
    }
    if ids.is_empty() {
        viewer.photo_id = None;
        viewer.index = None;
        return;
    }
    let index = previous_index.map(|value| value.min(ids.len() - 1)).unwrap_or(0);
    viewer.photo_id = Some(ids[index].clone());
    viewer.index = Some(index);
}

pub fn sync_viewer(order: &[String], viewer: &mut ViewerState, book: &ReviewBook) {
    let previous = viewer.index;
    correct_viewer(order, viewer, book, previous);
}

pub fn set_favorites_only(favorites_only: bool, order: &[String], viewer: &mut ViewerState, book: &ReviewBook) {
    viewer.favorites_only = favorites_only;
    let ids = book.preview_ids(order, favorites_only);
    if let Some(id) = viewer.photo_id.clone() {
        if let Some(index) = ids.iter().position(|item| item == &id) {
            viewer.index = Some(index);
            return;
        }
    }
    viewer.photo_id = ids.first().cloned();
    viewer.index = if ids.is_empty() { None } else { Some(0) };
}

pub fn toggle_like_with_viewer(photo_id: &str, order: &[String], viewer: &mut ViewerState, book: &mut ReviewBook) {
    let previous = viewer_position(order, viewer, book);
    book.toggle_like(photo_id);
    correct_viewer(order, viewer, book, previous);
}

pub fn apply_with_viewer(
    book: &mut ReviewBook,
    decision: Decision,
    group: &ReviewGroup,
    template_id: Option<&str>,
    order: &[String],
    viewer: &mut ViewerState,
) -> Option<ApplyOutcome> {
    let previous = viewer_position(order, viewer, book);
    let outcome = if decision == Decision::KeepBoth && template_id.is_some() {
        book.apply_inner(decision, group, template_id)?
    } else {
        book.apply(decision, group)?
    };
    correct_viewer(order, viewer, book, previous);
    Some(outcome)
}

pub fn undo_with_viewer(
    book: &mut ReviewBook,
    group: &ReviewGroup,
    order: &[String],
    viewer: &mut ViewerState,
) -> bool {
    let previous = viewer_position(order, viewer, book);
    if !book.undo(group) {
        return false;
    }
    correct_viewer(order, viewer, book, previous);
    true
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(value: &str) -> String {
        value.to_string()
    }

    fn names(ids: &[&str]) -> Vec<String> {
        ids.iter().map(|id| s(id)).collect()
    }

    fn group(id: &str, kind: GroupKind, members: &[&str]) -> ReviewGroup {
        ReviewGroup {
            id: s(id),
            kind,
            member_ids: names(members),
        }
    }

    fn normal() -> ReviewGroup {
        group("normal-0618", GroupKind::Normal, &["4142", "4145", "4146"])
    }

    fn similar() -> ReviewGroup {
        group(
            "similar-0618",
            GroupKind::Similar,
            &["4138", "4139", "4140", "4141"],
        )
    }

    #[test]
    fn normal_group_delete_like_keep_and_undo_one_step() {
        let g = normal();
        let mut book = ReviewBook::default();
        book.toggle_like("4142");
        assert!(book.photo("4142").liked);
        assert_eq!(book.photo("4142").like_revision, 1);

        let deleted = book.apply(Decision::Delete, &g).expect("delete");
        assert!(deleted.auto_kept.is_none());
        assert!(!deleted.show_auto_kept_hint);
        assert_eq!(book.photo("4142").disposition, Disposition::Deleted);
        assert!(!book.photo("4142").liked);
        assert_eq!(book.photo("4142").like_revision, 1);

        book.apply(Decision::LikeAndKeep, &g).expect("like and keep");
        book.apply(Decision::Keep, &g).expect("keep");

        let counts = book.counts(&g.member_ids);
        assert_eq!(counts.kept, 2);
        assert_eq!(counts.liked, 1);
        assert_eq!(counts.deleted, 1);
        assert_eq!(counts.processed(), 3);
        assert!(book.photo("4145").liked);
        assert_eq!(book.photo("4145").disposition, Disposition::Kept);
        assert!(!book.photo("4146").liked);
        assert!(book.pending(&g).is_empty());

        let blocked = book.clone();
        assert!(book.apply(Decision::Keep, &g).is_none());
        assert_eq!(book, blocked);

        assert!(book.undo(&g));
        let counts = book.counts(&g.member_ids);
        assert_eq!(counts.processed(), 2);
        assert_eq!(counts.total, 3);
        assert_eq!(book.pending(&g), names(&["4146"]));
        assert_eq!(book.photo("4142").disposition, Disposition::Deleted);
        assert!(!book.photo("4142").liked);
        assert_eq!(book.photo("4145").disposition, Disposition::Kept);
        assert!(book.photo("4145").liked);
        assert_eq!(book.group_review(&g.id).history.len(), 2);
    }

    #[test]
    fn keep_preserves_existing_like() {
        let g = normal();
        let mut book = ReviewBook::default();
        book.apply(Decision::Delete, &g).unwrap();
        book.apply(Decision::Keep, &g).unwrap();
        book.toggle_like("4146");
        let revision = book.photo("4146").like_revision;
        assert!(book.photo("4146").liked);
        book.apply(Decision::Keep, &g).unwrap();
        assert_eq!(book.photo("4146").disposition, Disposition::Kept);
        assert!(book.photo("4146").liked);
        assert_eq!(book.photo("4146").like_revision, revision);
    }

    #[test]
    fn normal_group_rejects_similar_decisions() {
        let g = normal();
        let mut book = ReviewBook::default();
        let before = book.clone();
        assert!(book.apply(Decision::KeepLeft, &g).is_none());
        assert!(book.apply(Decision::DeleteBoth, &g).is_none());
        assert_eq!(book, before);
    }

    #[test]
    fn similar_keep_right_then_left_template_auto_keeps_third() {
        let g = similar();
        let mut book = ReviewBook::default();
        assert!(book.apply(Decision::Delete, &g).is_none());
        assert!(book.apply(Decision::Keep, &g).is_none());
        assert!(book.pending(&g).len() == 4);

        let kept_right = book.apply(Decision::KeepRight, &g).unwrap();
        assert!(kept_right.auto_kept.is_none());
        assert_eq!(book.pending(&g), names(&["4139", "4140", "4141"]));
        assert_eq!(book.photo("4138").disposition, Disposition::Deleted);
        assert!(book.group_review(&g.id).template_photo_id.is_none());

        let prompt = book.begin_keep_both(&g).expect("more than two pending");
        assert_eq!(prompt.left, "4139");
        assert_eq!(prompt.right, "4140");
        let before = book.clone();
        assert!(book.confirm_keep_both(&g, &prompt, "4141").is_none());
        book.cancel_keep_both(&prompt);
        assert_eq!(book, before);
        assert!(book.apply(Decision::KeepBoth, &g).is_none());
        assert_eq!(book, before);

        let outcome = book
            .confirm_keep_both(&g, &prompt, "4139")
            .expect("confirm left template");
        assert_eq!(outcome.auto_kept.as_deref(), Some("4141"));
        assert_eq!(outcome.template_photo_id.as_deref(), Some("4141"));
        assert_eq!(outcome.processed, 3);
        assert!(outcome.show_auto_kept_hint);
        assert!(book.pending(&g).is_empty());
        assert_eq!(book.photo("4139").disposition, Disposition::Kept);
        assert_eq!(book.photo("4140").disposition, Disposition::Kept);
        assert_eq!(book.photo("4141").disposition, Disposition::Kept);
        let step = book.group_review(&g.id).history.last().unwrap().clone();
        assert_eq!(step.auto_kept.as_deref(), Some("4141"));
        assert!(show_auto_kept_hint(&step.auto_kept, step.changes.len()));
        assert_eq!(
            book.group_review(&g.id).template_photo_id.as_deref(),
            Some("4141")
        );

        let frozen = book.clone();
        assert!(book.apply(Decision::KeepLeft, &g).is_none());
        assert_eq!(book, frozen);

        assert!(book.undo(&g));
        assert_eq!(book.pending(&g), names(&["4139", "4140", "4141"]));
        assert_eq!(book.photo("4138").disposition, Disposition::Deleted);
        assert!(book.group_review(&g.id).template_photo_id.is_none());
        assert_eq!(book.group_review(&g.id).history.len(), 1);

        assert!(book.undo(&g));
        assert_eq!(book.pending(&g), names(&["4138", "4139", "4140", "4141"]));
        assert!(book.group_review(&g.id).template_photo_id.is_none());
        assert!(book.group_review(&g.id).history.is_empty());
        assert_eq!(book.photo("4138").disposition, Disposition::Pending);
        assert!(!book.undo(&g));
    }

    #[test]
    fn keep_both_right_template_then_keep_left_does_not_hint() {
        let g = similar();
        let mut book = ReviewBook::default();
        let prompt = book.begin_keep_both(&g).unwrap();
        let first = book.confirm_keep_both(&g, &prompt, "4139").unwrap();
        assert!(first.auto_kept.is_none());
        assert!(!first.show_auto_kept_hint);
        assert_eq!(first.processed, 2);
        assert_eq!(
            book.group_review(&g.id).template_photo_id.as_deref(),
            Some("4139")
        );
        assert_eq!(book.pending(&g), names(&["4140", "4141"]));

        let second = book.apply(Decision::KeepLeft, &g).unwrap();
        assert_eq!(second.auto_kept.as_deref(), Some("4140"));
        assert_eq!(second.template_photo_id.as_deref(), Some("4140"));
        assert_eq!(second.processed, 2);
        assert!(!second.show_auto_kept_hint);
        assert_eq!(book.photo("4140").disposition, Disposition::Kept);
        assert_eq!(book.photo("4141").disposition, Disposition::Deleted);
        assert_eq!(
            book.group_review(&g.id).template_photo_id.as_deref(),
            Some("4140")
        );
    }

    #[test]
    fn last_two_keep_both_needs_no_prompt_and_empty_queue_keeps_old_template() {
        let g = similar();
        let mut book = ReviewBook::default();
        let prompt = book.begin_keep_both(&g).unwrap();
        book.confirm_keep_both(&g, &prompt, "4138").unwrap();
        assert_eq!(
            book.group_review(&g.id).template_photo_id.as_deref(),
            Some("4138")
        );
        assert_eq!(book.pending(&g), names(&["4140", "4141"]));
        assert!(book.begin_keep_both(&g).is_none());

        let mut deleted = book.clone();
        let kept = book.apply(Decision::KeepBoth, &g).unwrap();
        assert!(kept.auto_kept.is_none());
        assert!(!kept.show_auto_kept_hint);
        assert_eq!(kept.processed, 2);
        assert!(book.pending(&g).is_empty());
        assert_eq!(
            book.group_review(&g.id).template_photo_id.as_deref(),
            Some("4138")
        );

        let cleared = deleted.apply(Decision::DeleteBoth, &g).unwrap();
        assert!(cleared.auto_kept.is_none());
        assert!(deleted.pending(&g).is_empty());
        assert_eq!(
            deleted.group_review(&g.id).template_photo_id.as_deref(),
            Some("4138")
        );
        assert_eq!(deleted.photo("4140").disposition, Disposition::Deleted);
        assert_eq!(deleted.photo("4141").disposition, Disposition::Deleted);
    }

    #[test]
    fn single_pending_similar_photo_is_not_auto_kept() {
        let g = group("solo", GroupKind::Similar, &["4141"]);
        let mut book = ReviewBook::default();
        book.groups.insert(
            g.id.clone(),
            GroupReviewState {
                template_photo_id: Some(s("old")),
                ..GroupReviewState::default()
            },
        );
        let outcome = book.apply(Decision::Keep, &g).unwrap();
        assert!(outcome.auto_kept.is_none());
        assert!(!outcome.show_auto_kept_hint);
        assert_eq!(book.photo("4141").disposition, Disposition::Kept);
        assert_eq!(
            book.group_review(&g.id).template_photo_id.as_deref(),
            Some("old")
        );
        assert!(book.apply(Decision::KeepLeft, &g).is_none());
    }

    #[test]
    fn side_delete_equals_keeping_the_other_side() {
        let g = similar();
        let mut by_button = ReviewBook::default();
        let mut by_keep = ReviewBook::default();
        by_button
            .apply(decision_for_side_delete(0).unwrap(), &g)
            .unwrap();
        by_keep.apply(Decision::KeepRight, &g).unwrap();
        assert_eq!(by_button.photo("4138").disposition, Disposition::Deleted);
        assert_eq!(by_button.pending(&g), by_keep.pending(&g));
        assert_eq!(by_button.photo("4138"), by_keep.photo("4138"));
        assert_eq!(by_button.group_review(&g.id), by_keep.group_review(&g.id));

        let g = similar();
        let mut by_button = ReviewBook::default();
        let mut by_keep = ReviewBook::default();
        by_button
            .apply(decision_for_side_delete(1).unwrap(), &g)
            .unwrap();
        by_keep.apply(Decision::KeepLeft, &g).unwrap();
        assert_eq!(by_button.pending(&g), names(&["4138", "4140", "4141"]));
        assert_eq!(by_button.photo("4139").disposition, Disposition::Deleted);
        assert_eq!(by_button.group_review(&g.id), by_keep.group_review(&g.id));
    }

    #[test]
    fn like_revision_undo_restores_like_only_when_unchanged() {
        let g = normal();

        let mut direct = ReviewBook::default();
        direct.toggle_like("4142");
        assert_eq!(direct.photo("4142").like_revision, 1);
        direct.apply(Decision::Delete, &g).unwrap();
        assert!(!direct.photo("4142").liked);
        assert_eq!(direct.photo("4142").like_revision, 1);
        assert!(direct.undo(&g));
        assert_eq!(direct.photo("4142").disposition, Disposition::Pending);
        assert!(direct.photo("4142").liked);
        assert_eq!(direct.photo("4142").like_revision, 1);
        assert_eq!(direct.pending(&g), names(&["4142", "4145", "4146"]));
        let counts = direct.counts(&g.member_ids);
        assert_eq!(counts.processed(), 0);
        assert_eq!(counts.deleted, 0);
        assert_eq!(counts.liked, 1);

        let mut revised = ReviewBook::default();
        revised.toggle_like("4142");
        revised.apply(Decision::Delete, &g).unwrap();
        revised.toggle_like("4142");
        assert!(revised.photo("4142").liked);
        assert_eq!(revised.photo("4142").like_revision, 2);
        revised.toggle_like("4142");
        assert!(!revised.photo("4142").liked);
        assert_eq!(revised.photo("4142").like_revision, 3);
        assert!(revised.undo(&g));
        assert_eq!(revised.photo("4142").disposition, Disposition::Pending);
        assert!(!revised.photo("4142").liked);
        assert_eq!(revised.photo("4142").like_revision, 3);
        let counts = revised.counts(&g.member_ids);
        assert_eq!(counts.processed(), 0);
        assert_eq!(counts.liked, 0);
        assert_eq!(revised.pending(&g).first().map(String::as_str), Some("4142"));
    }

    #[test]
    fn undo_does_not_touch_another_group_and_empty_history_fails() {
        let normal = normal();
        let similar = similar();
        let mut book = ReviewBook::default();
        assert!(!book.undo(&normal));
        book.apply(Decision::Delete, &normal).unwrap();
        book.apply(Decision::KeepRight, &similar).unwrap();
        assert!(book.undo(&similar));
        assert_eq!(book.photo("4142").disposition, Disposition::Deleted);
        assert_eq!(book.group_review(&normal.id).history.len(), 1);
        assert!(book.group_review(&similar.id).history.is_empty());
        assert_eq!(book.photo("4138").disposition, Disposition::Pending);
        let before = book.clone();
        assert!(!book.undo(&similar));
        assert_eq!(book, before);
    }

    #[test]
    fn clear_delete_mark_does_not_touch_like_or_revision() {
        let g = normal();
        let mut book = ReviewBook::default();
        book.toggle_like("4142");
        book.apply(Decision::Delete, &g).unwrap();
        assert!(!book.photo("4142").liked);
        assert_eq!(book.photo("4142").like_revision, 1);
        let before = book.clone();
        assert!(!book.clear_delete_mark("4145"));
        assert_eq!(book, before);
        assert!(book.clear_delete_mark("4142"));
        assert_eq!(book.photo("4142").disposition, Disposition::Pending);
        assert!(!book.photo("4142").liked);
        assert_eq!(book.photo("4142").like_revision, 1);
        assert!(book.group_review(&g.id).history.len() == 1);

        let ids = names(&["4142", "missing", "4145"]);
        book.apply(Decision::Delete, &g).unwrap();
        book.apply(Decision::Delete, &g).unwrap();
        assert_eq!(book.clear_selected_delete_marks(&ids), 2);
        assert_eq!(book.photo("4142").disposition, Disposition::Pending);
        assert_eq!(book.photo("4145").disposition, Disposition::Pending);
        assert_eq!(book.photo("4142").like_revision, 1);
        assert!(!book.photo("4145").liked);
    }

    #[test]
    fn reconcile_keeps_history_only_when_the_group_is_unchanged() {
        let g = normal();
        let mut book = ReviewBook::default();
        book.toggle_like("4142");
        book.apply(Decision::Keep, &g).unwrap();
        let mut rotated = book.group_review(&g.id);
        rotated.rotation = 90;
        book.groups.insert(g.id.clone(), rotated);

        let mut changed = g.clone();
        changed.member_ids.pop();
        book.reconcile(&[g.clone()], &[changed]);
        assert!(book.group_review(&g.id).history.is_empty());
        assert!(book.group_review(&g.id).template_photo_id.is_none());
        assert_eq!(book.group_review(&g.id).rotation, 90);
        assert!(book.photo("4142").liked);

        book.apply(Decision::Keep, &g).unwrap();
        let other = group("gone", GroupKind::Normal, &["1"]);
        book.groups.insert(other.id.clone(), GroupReviewState::default());
        book.reconcile(&[g.clone(), other.clone()], &[g.clone()]);
        assert_eq!(book.group_review(&g.id).history.len(), 1);
        assert!(book.group_review(&other.id).history.is_empty());
        assert!(book.groups.get(&other.id).is_none());
    }

    #[test]
    fn favorites_only_corrects_position_without_restoring_like() {
        let order = names(&["4142", "4145", "4146"]);
        let mut book = ReviewBook::default();
        book.toggle_like("4142");
        book.toggle_like("4145");
        book.toggle_like("4146");
        let mut viewer = ViewerState {
            photo_id: Some(s("4145")),
            index: Some(1),
            favorites_only: true,
        };
        assert_eq!(book.preview_ids(&order, true), order);
        toggle_like_with_viewer("4145", &order, &mut viewer, &mut book);
        assert!(!book.photo("4145").liked);
        assert_eq!(book.photo("4145").like_revision, 2);
        assert_eq!(viewer.photo_id.as_deref(), Some("4146"));
        assert_eq!(viewer.index, Some(1));

        set_favorites_only(false, &order, &mut viewer, &book);
        assert!(!viewer.favorites_only);
        assert_eq!(viewer.photo_id.as_deref(), Some("4146"));
        assert_eq!(viewer.index, Some(2));

        viewer.photo_id = Some(s("4145"));
        viewer.index = Some(1);
        set_favorites_only(true, &order, &mut viewer, &book);
        assert_eq!(viewer.photo_id.as_deref(), Some("4142"));
        assert_eq!(viewer.index, Some(0));

        book.toggle_like("4142");
        book.toggle_like("4146");
        sync_viewer(&order, &mut viewer, &book);
        assert!(viewer.photo_id.is_none());
        assert!(viewer.index.is_none());
    }
}

// version: 1.0
// author: wilbur
// decription: 可见缩略图的来源键与有界缓存

use std::collections::VecDeque;
use std::sync::Arc;

use crate::canvas::{DisplaySource, RgbaImage};

pub const THUMBNAIL_LONG_EDGE: i32 = 320;
pub const MAX_VISIBLE_THUMBNAILS: usize = 128;
const MAX_CACHE_ENTRIES: usize = 160;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ThumbnailKey {
    pub library_id: String,
    pub revision: u128,
    pub photo_id: String,
    pub source: DisplaySource,
    pub content_version: u64,
}

pub type Thumbnail = Result<Arc<RgbaImage>, String>;

#[derive(Default)]
pub struct ThumbnailCache {
    entries: VecDeque<(ThumbnailKey, Thumbnail)>,
}

impl ThumbnailCache {
    pub fn get(&self, key: &ThumbnailKey) -> Option<&Thumbnail> {
        self.entries.iter().find(|(cached, _)| cached == key).map(|(_, value)| value)
    }

    pub fn remove(&mut self, key: &ThumbnailKey) {
        if let Some(index) = self.entries.iter().position(|(cached, _)| cached == key) {
            self.entries.remove(index);
        }
    }

    pub fn retain_revision(&mut self, revision: u128) {
        self.entries.retain(|(key, _)| key.revision == revision);
    }

    pub fn touch(&mut self, key: &ThumbnailKey) {
        if let Some(index) = self.entries.iter().position(|(cached, _)| cached == key) {
            let entry = self.entries.remove(index).expect("cached thumbnail");
            self.entries.push_back(entry);
        }
    }

    pub fn insert(&mut self, key: ThumbnailKey, value: Thumbnail) {
        self.remove(&key);
        self.entries.push_back((key, value));
        let budget = pickpick_rules::BudgetLimits::current().thumbnail_bytes;
        while self.entries.len() > MAX_CACHE_ENTRIES || self.bytes() > budget {
            self.entries.pop_front();
        }
    }

    pub fn bytes(&self) -> u64 {
        self.entries.iter().map(|(_, value)| value.as_ref().map_or(0, |image| image.rgba.len() as u64)).sum()
    }
}

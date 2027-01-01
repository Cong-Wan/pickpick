// version: 1.1
// author: wilbur
// decription: 窗口与后台会话的事件队列、最新帧和选片进度保存

//! 窗口只持有已经发布的绘制表。会话独占原生任务、磁盘凭据与解码，
//! 分析句柄在同一工作线程创建、取消和释放，不跨线程共享原生指针。

use std::sync::{Arc, Mutex, atomic::{AtomicBool, AtomicU64, Ordering}};
use std::sync::mpsc::{self, SyncSender, Receiver, TryRecvError};
use std::time::Duration;
use pickpick_core::{AppDialog, AppRoute, SessionTokens};
use crate::canvas::TextureSlot;
use crate::present::{present, DisplayList};
use crate::session::{Shell, ShellEffect};
use crate::theme::{INITIAL_WIDTH, INITIAL_HEIGHT};

#[derive(Clone, Debug, PartialEq, Eq)]
struct Scope {
    tokens: SessionTokens,
    route: AppRoute,
    dialog: Option<AppDialog>,
    sheet: bool,
    focus: [Option<String>; 2],
    day: Option<String>,
    group: Option<String>,
    selection: Option<std::collections::BTreeSet<String>>,
}

impl Scope {
    fn capture(shell: &Shell) -> Self {
        Self {
            tokens: shell.tokens(), route: shell.route, dialog: shell.dialog.clone(),
            sheet: shell.review.is_some() || shell.full_text.is_some(),
            day: shell.selected_day.clone(),
            group: shell.selected_group.clone(),
            selection: shell.trash.as_ref().map(|trash| trash.selected.clone()),
            focus: std::array::from_fn(|index| shell.slots[index].key.as_ref().map(|key| key.photo_id.clone())),
        }
    }
}

pub struct Frame {
    pub list: DisplayList,
    pub slots: [TextureSlot; 2],
    pub route: AppRoute,
    pub modal: bool,
    pub zoom: f64,
    pub serial: u64,
    pub size: (f64, f64),
    pub busy: bool,
    pub waiting_for_present: bool,
    scope: Scope,
}

type Apply = Box<dyn FnOnce(&mut Shell) + Send>;
struct Event {
    scope: Option<Scope>,
    serial: u64,
    apply: Apply,
}

#[derive(Default)]
struct Shared {
    latest: Mutex<Option<Frame>>,
    wake_window: Option<Arc<dyn Fn() + Send + Sync>>,
    viewport: Mutex<Option<(f64, f64)>>,
    presented: AtomicU64,
    stopped: AtomicBool,
    serial: AtomicU64,
    latest_drop: AtomicU64,
    overflow: AtomicBool,
    cancel_through: AtomicU64,
    input_through: AtomicU64,
    input_reset: AtomicBool,
    cancel_analysis: AtomicBool,
    cancel: Mutex<Option<(u64, Arc<AtomicBool>)>>,
}

/// Input and completion use different slots. A busy decoder cannot back up the
/// event thread or leave a FIFO full of decoded originals behind it.
pub struct Desktop {
    commands: SyncSender<Event>,
    shared: Arc<Shared>,
    pub frame: Option<Frame>,
    size: (f64, f64),
    overlay_revision: u64,
    worker: Option<std::thread::JoinHandle<()>>,
}

impl Desktop {
    #[allow(dead_code)] // Independent production-entry acceptance programs do not need a window.
    pub fn start() -> Result<Self, String> {
        Self::start_with_wake(None)
    }

    pub fn start_with_wake(wake_window: Option<Arc<dyn Fn() + Send + Sync>>) -> Result<Self, String> {
        let (commands, events) = mpsc::sync_channel(32);
        let shared = Arc::new(Shared { wake_window, ..Shared::default() });
        let owner = shared.clone();
        let worker = std::thread::Builder::new().name("pickpick-session".into())
            .spawn(move || drive(owner, events)).map_err(|error| error.to_string())?;
        Ok(Self { commands, shared, frame: None, size: (INITIAL_WIDTH, INITIAL_HEIGHT), overlay_revision: 0, worker: Some(worker) })
    }

    fn wake_worker(&self) {
        if let Some(worker) = &self.worker { worker.thread().unpark(); }
    }

    pub fn send(&self, task: impl FnOnce(&mut Shell) + Send + 'static) -> bool {
        let scope = self.frame.as_ref().filter(|frame| !frame.waiting_for_present && !frame.busy).map(|frame| frame.scope.clone());
        if scope.is_none() { return false; }
        self.enqueue(scope, Box::new(task))
    }

    pub fn navigate(&self, task: impl FnOnce(&mut Shell) + Send + 'static) -> bool {
        if !self.frame.as_ref().is_some_and(|frame| frame.route == AppRoute::Preview && !frame.modal) { return self.send(task); }
        self.cancel_active();
        let mut scope = self.frame.as_ref().expect("preview").scope.clone();
        scope.focus = [None, None];
        self.enqueue(Some(scope), Box::new(task))
    }

    pub fn drop_folder(&self, path: std::path::PathBuf) {
        self.drop_folders(vec![path]);
    }

    pub fn drop_folders(&self, paths: Vec<std::path::PathBuf>) {
        if self.frame.as_ref().is_some_and(|frame| frame.modal && !frame.busy) { return; }
        if paths.len() != 1 {
            self.send(move |shell| shell.accept_drop(&paths));
            return;
        }
        self.cancel_active();
        self.enqueue(None, Box::new(move |shell| {
            if !paths[0].is_dir() {
                shell.accept_drop(&paths);
                return;
            }
            if shell.route == AppRoute::Analysis {
                shell.cancel_analysis_request();
                if shell.dialog.is_some() { shell.on_control(crate::session::ControlId::CancelDialog, u128::MAX); }
            }
            shell.accept_drop(&paths);
        }));
    }

    pub fn invalidate_input(&self) {
        self.shared.input_through.store(self.shared.serial.load(Ordering::Acquire), Ordering::Release);
        self.shared.input_reset.store(true, Ordering::Release);
        self.wake_worker();
    }

    fn enqueue(&self, scope: Option<Scope>, apply: Apply) -> bool {
        let serial = self.shared.serial.fetch_add(1, Ordering::AcqRel) + 1;
        let dropped = scope.is_none();
        match self.commands.try_send(Event { scope, serial, apply }) {
            Ok(()) => {
                if dropped { self.shared.latest_drop.store(serial, Ordering::Release); }
                self.wake_worker();
                true
            }
            Err(_) => {
                self.shared.overflow.store(true, Ordering::Release);
                self.wake_worker();
                false
            }
        }
    }

    pub fn width(&self) -> f64 { self.size.0 }
    pub fn height(&self) -> f64 { self.size.1 }

    pub fn resize(&mut self, width: f64, height: f64) {
        if self.size != (width, height) {
            self.size = (width, height);
            *self.shared.viewport.lock().expect("viewport") = Some(self.size);
            self.wake_worker();
        }
    }

    pub fn refresh(&mut self) -> bool {
        let next = self.shared.latest.lock().expect("latest frame").take();
        let Some(frame) = next else { return false; };
        if self.frame.as_ref().is_none_or(|old| !old.list.same_overlay(&frame.list)) {
            self.overlay_revision = self.overlay_revision.wrapping_add(1);
        }
        self.frame = Some(frame);
        true
    }

    pub fn overlay_revision(&self) -> u64 { self.overlay_revision }

    pub fn presented(&self) {
        if let Some(frame) = &self.frame {
            if frame.waiting_for_present { self.shared.presented.store(frame.serial, Ordering::Release); }
        }
    }

    pub fn cancel(&self) {
        // Escape also invalidates commands that have been queued but have not
        // acquired an active cancellation flag yet.
        self.shared.cancel_through.store(self.shared.serial.load(Ordering::Acquire), Ordering::Release);
        self.shared.cancel_analysis.store(true, Ordering::Release);
        self.cancel_active();
        self.wake_worker();
    }

    pub fn cancel_import(&self, serial: u64) {
        if let Some((active, flag)) = self.shared.cancel.lock().expect("cancel").as_ref() {
            if *active == serial { flag.store(true, Ordering::Release); }
        }
    }

    fn cancel_active(&self) {
        if let Some((_, flag)) = self.shared.cancel.lock().expect("cancel").as_ref() {
            flag.store(true, Ordering::Release);
        }
    }

    pub fn texture_error(&self, index: usize, version: u64, message: String) {
        self.send(move |shell| {
            if shell.slots[index].pixel_version == version { shell.fail_texture(index, message); }
        });
    }

    pub fn shutdown(&mut self) {
        self.shared.stopped.store(true, Ordering::Release);
        self.cancel_active();
        self.wake_worker();
    }

    /// Called only after winit has stopped dispatching callbacks.
    pub fn finish(&mut self) -> Result<(), String> {
        self.shutdown();
        if let Some(worker) = self.worker.take() { worker.join().map_err(|_| "后台会话异常退出，请检查保护日志".to_string())?; }
        Ok(())
    }
}

impl Drop for Desktop {
    fn drop(&mut self) { self.shutdown(); }
}

fn publish(shared: &Shared, shell: &Shell, size: (f64, f64), serial: u64, wait: bool) {
    let frame = Frame {
        list: present(shell, size.0, size.1), slots: shell.slots.clone(), route: shell.route,
        modal: shell.dialog.is_some() || shell.review.is_some() || shell.full_text.is_some(),
        zoom: shell.canvas.zoom, scope: Scope::capture(shell), serial, size, waiting_for_present: wait, busy: shell.busy,
    };
    let previous = shared.latest.lock().expect("latest frame").replace(frame);
    if previous.is_none() {
        if let Some(wake) = &shared.wake_window { wake(); }
    }
}

fn drive(shared: Arc<Shared>, events: Receiver<Event>) {
    let mut shell = Shell::new();
    shell.loadHistoryEntries();
    let mut size = (INITIAL_WIDTH, INITIAL_HEIGHT);
    let mut serial = 0;
    let mut dirty = true;
    let mut last_analysis = std::time::Instant::now();
    let mut visible_thumbnails = Vec::new();
    while !shared.stopped.load(Ordering::Acquire) {
        if let Some(next) = shared.viewport.lock().expect("viewport").take() {
            size = next;
            shell.set_group_viewport(size.0, size.1);
            dirty = true;
        }
        if shared.input_reset.swap(false, Ordering::AcqRel) {
            shell.cancel_pointer();
        }
        if shared.overflow.swap(false, Ordering::AcqRel) {
            shell.cancel_pointer();
            shell.notice = Some("输入队列已满，未接收后续动作，请重新操作".to_string());
            dirty = true;
        }
        if shell.flushProgressHistory() {
            dirty = true;
        }
        if shared.cancel_analysis.swap(false, Ordering::AcqRel) && shell.route == AppRoute::Analysis {
            shell.cancel_analysis_request();
            dirty = true;
        }
        if dirty && serial >= shared.latest_drop.load(Ordering::Acquire) {
            let mut keys = Vec::new();
            let show_thumbnails = match shell.dialog {
                Some(AppDialog::Template { .. } | AppDialog::TrashManifest { .. }) => true,
                None => matches!(shell.route, AppRoute::Groups | AppRoute::Preview),
                _ => false,
            };
            if !shell.busy && show_thumbnails && shell.full_text.is_none() && shell.review.is_none() {
                for thumb in present(&shell, size.0, size.1).thumbnails {
                    if shell.dialog.is_some() && !thumb.overlay { continue; }
                    if !keys.contains(&thumb.key) { keys.push(thumb.key); }
                    if keys.len() >= crate::session::thumbnail::MAX_VISIBLE_THUMBNAILS { break; }
                }
            }
            if keys != visible_thumbnails {
                shell.reconcile_thumbnails(&keys);
                visible_thumbnails = keys;
            }
            publish(&shared, &shell, size, serial, false);
            dirty = false;
        }
        let event = match events.try_recv() {
            Ok(event) => Some(event),
            Err(TryRecvError::Empty) => {
                if let Some(key) = visible_thumbnails.iter().find(|key| shell.thumbnail(key).is_none()) {
                    // There is only one in-flight thumbnail, between foreground commands.
                    shell.load_thumbnail(key);
                    dirty = true;
                    continue;
                }
                if shell.route == AppRoute::Analysis {
                    std::thread::park_timeout(Duration::from_millis(30).saturating_sub(last_analysis.elapsed()));
                } else if let Some(delay) = shell.progressSaveDelay() {
                    std::thread::park_timeout(delay);
                } else {
                    std::thread::park();
                }
                None
            }
            Err(TryRecvError::Disconnected) => break,
        };
        if shared.stopped.load(Ordering::Acquire) { break; }
        if let Some(event) = event {
            if shared.input_reset.swap(false, Ordering::AcqRel) {
                shell.cancel_pointer();
            }
            let stale = event.scope.as_ref().is_some_and(|scope| {
                let mut current = Scope::capture(&shell);
                if scope.route == AppRoute::Preview && scope.focus == [None, None] { current.focus = [None, None]; }
                *scope != current
            });
            let invalid_input = event.scope.is_some() && event.serial <= shared.input_through.load(Ordering::Acquire);
            if event.serial <= shared.cancel_through.load(Ordering::Acquire)
                || event.serial < shared.latest_drop.load(Ordering::Acquire) || stale || invalid_input {
                serial = event.serial;
                shell.cancel_pointer();
                dirty = true;
                continue;
            }
            serial = event.serial;
            let cancel = Arc::new(AtomicBool::new(false));
            *shared.cancel.lock().expect("cancel") = Some((serial, cancel.clone()));
            shell.work_cancel = Some(cancel.clone());
            if shared.stopped.load(Ordering::Acquire) { break; }
            if serial <= shared.cancel_through.load(Ordering::Acquire) || serial < shared.latest_drop.load(Ordering::Acquire)
                || (event.scope.is_some() && serial <= shared.input_through.load(Ordering::Acquire)) {
                shell.cancel_pointer();
                shell.work_cancel = None;
                *shared.cancel.lock().expect("cancel") = None;
                dirty = true;
                continue;
            }
            let publisher = shared.clone();
            shell.before_operation = Some(Box::new(move |state| {
                // A frame is acknowledged only after SurfaceTexture::present.
                if !matches!(state.dialog, Some(AppDialog::TrashExecuting { .. })) {
                    if serial < publisher.latest_drop.load(Ordering::Acquire) { return false; }
                    let viewport = publisher.viewport.lock().expect("viewport").unwrap_or(size);
                    publish(&publisher, state, viewport, serial, false);
                    return !publisher.stopped.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire);
                }
                publish(&publisher, state, size, serial, true);
                let deadline = std::time::Instant::now() + Duration::from_secs(20);
                while publisher.presented.load(Ordering::Acquire) != serial {
                    if std::time::Instant::now() >= deadline { return false; }
                    if publisher.stopped.load(Ordering::Acquire) || cancel.load(Ordering::Acquire) { return false; }
                    std::thread::sleep(Duration::from_millis(4));
                }
                !publisher.stopped.load(Ordering::Acquire) && !cancel.load(Ordering::Acquire)
            }));
            (event.apply)(&mut shell);
            if matches!(shell.take_effect(), ShellEffect::PickFolder) && !shared.stopped.load(Ordering::Acquire) { shell.complete_folder_pick(); }
            shell.before_operation = None;
            shell.work_cancel = None;
            *shared.cancel.lock().expect("cancel") = None;
            dirty = true;
        }
        if shell.route == AppRoute::Analysis && !shared.stopped.load(Ordering::Acquire)
            && !shared.cancel_analysis.load(Ordering::Acquire) && last_analysis.elapsed() >= Duration::from_millis(30) {
            shell.pump();
            dirty = true;
            last_analysis = std::time::Instant::now();
        }
    }
    shell.close_window();
}

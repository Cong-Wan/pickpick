// version: 1.0
// author: wilbur
// decription: winit 窗口与 wgpu 绘制

//! 内容区初始 1360×860 DIP，最小 960×640。标题栏固定浅色，画布颜色仍用 sRGB 令牌。
//! 照片是单独的 GPU 纹理。缩放只改四边形，不重新上传。界面文字叠在上面。

use std::sync::Arc;
use std::time::Instant;

use cosmic_text::{Attrs, Buffer, Color, Family, FontSystem, Metrics, Shaping, SwashCache, Wrap};
use wgpu::util::DeviceExt;
use winit::application::ApplicationHandler;
use winit::dpi::{LogicalSize, PhysicalPosition};
use winit::event::{ElementState, MouseButton, MouseScrollDelta, WindowEvent};
use winit::event_loop::{ActiveEventLoop, EventLoop};
use winit::keyboard::{Key, ModifiersState, NamedKey, PhysicalKey};
use winit::platform::windows::{IconExtWindows, WindowAttributesExtWindows};
use winit::window::{Icon, Theme, Window, WindowId};

use crate::canvas::{rgba_len, resize_rgba, OriginalRequestKey, TextureSlot};
use crate::present::{ButtonCmd, ButtonStyle, DisplayList, IconKind};
#[path = "desktop.rs"]
mod desktop;
use desktop::{Desktop, Frame};
use crate::theme::{is_cjk, Srgb, FONT_CJK, FONT_LATIN, INITIAL_HEIGHT, INITIAL_WIDTH, MIN_HEIGHT, MIN_WIDTH};
use pickpick_rules::{LogicalKey, Modifiers};

struct Gpu {
    window: Arc<Window>,
    surface: wgpu::Surface<'static>,
    device: wgpu::Device,
    queue: wgpu::Queue,
    config: wgpu::SurfaceConfiguration,
    pipeline: wgpu::RenderPipeline,
    sampler: wgpu::Sampler,
    bind_layout: wgpu::BindGroupLayout,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum PointerTarget {
    Control(crate::session::ControlId),
    CancelImport(u64),
    Photo(OriginalRequestKey),
    Blank,
}

struct App {
    desktop: Desktop,
    gpu: Option<Gpu>,
    font_system: FontSystem,
    swash: SwashCache,
    modifiers: ModifiersState,
    cursor: PhysicalPosition<f64>,
    press: Option<PhysicalPosition<f64>>,
    pressed_target: Option<PointerTarget>,
    pressed_key: Option<(PhysicalKey, LogicalKey)>,
    dropped_paths: Vec<std::path::PathBuf>,
    dragging: bool,
    last_click: Option<(Instant, PhysicalPosition<f64>, OriginalRequestKey)>,
    photo_textures: [Option<wgpu::Texture>; 2],
    photo_stamps: [Option<TextureStamp>; 2],
    overlay_pixels: Vec<u8>,
    overlay_texture: Option<wgpu::Texture>,
    overlay_stamp: Option<(u64, u32, u32, u64)>,
    hover: Option<PointerTarget>,
    cursor_inside: bool,
    pointer_revision: u64,
    painted_pointer_revision: u64,
}

pub fn run() -> Result<(), String> {
    let event_loop = EventLoop::<()>::with_user_event().build().map_err(|error| error.to_string())?;
    event_loop.set_control_flow(winit::event_loop::ControlFlow::Wait);
    let proxy = event_loop.create_proxy();
    let mut app = App {
        desktop: Desktop::start_with_wake(Some(Arc::new(move || { let _ = proxy.send_event(()); })))?,
        gpu: None,
        font_system: FontSystem::new(),
        swash: SwashCache::new(),
        modifiers: ModifiersState::empty(),
        cursor: PhysicalPosition::new(0.0, 0.0),
        press: None,
        pressed_target: None,
        pressed_key: None,
        dropped_paths: Vec::new(),
        dragging: false,
        last_click: None,
        photo_textures: [None, None],
        photo_stamps: [None, None],
        overlay_pixels: Vec::new(),
        overlay_texture: None,
        overlay_stamp: None,
        hover: None,
        cursor_inside: false,
        pointer_revision: 0,
        painted_pointer_revision: 0,
    };
    let result = event_loop.run_app(&mut app).map_err(|error| error.to_string());
    app.desktop.finish()?;
    result
}

impl ApplicationHandler for App {
    fn resumed(&mut self, event_loop: &ActiveEventLoop) {
        if self.gpu.is_some() {
            return;
        }
        match Gpu::new(event_loop) {
            Ok(gpu) => {
                gpu.window.request_redraw();
                self.gpu = Some(gpu);
            }
            Err(message) => {
                eprintln!("{message}");
                event_loop.exit();
            }
        }
    }

    fn user_event(&mut self, _event_loop: &ActiveEventLoop, _event: ()) {
        self.desktop.refresh();
        self.update_hover();
        if let Some(gpu) = &self.gpu { gpu.window.request_redraw(); }
    }

    fn window_event(&mut self, event_loop: &ActiveEventLoop, _id: WindowId, event: WindowEvent) {
        match event {
            WindowEvent::CloseRequested => {
                self.desktop.shutdown();
                event_loop.exit();
            }
            WindowEvent::ModifiersChanged(modifiers) => {
                self.modifiers = modifiers.state();
            }
            WindowEvent::KeyboardInput { event, is_synthetic, .. } => {
                if is_synthetic { return; }
                let pressed = event.state == ElementState::Pressed;
                let physical = event.physical_key;
                let logical = if pressed && !event.repeat {
                    let logical = logical_key(&event.logical_key);
                    self.pressed_key = Some((physical, logical));
                    self.press = None;
                    self.pressed_target = None;
                    self.invalidate_pointer_paint();
                    self.dragging = false;
                    self.last_click = None;
                    logical
                } else {
                    let Some((held, logical)) = self.pressed_key else { return; };
                    if held != physical { return; }
                    if !pressed { self.pressed_key = None; }
                    logical
                };
                let modifiers = Modifiers {
                    ctrl: self.modifiers.control_key(),
                    alt: self.modifiers.alt_key(),
                    shift: self.modifiers.shift_key(),
                };
                if logical == LogicalKey::Escape && pressed {
                    self.desktop.cancel();
                    if self.desktop.frame.as_ref().is_some_and(|frame| frame.busy || frame.waiting_for_present) { return; }
                }
                let repeat = event.repeat;
                if matches!(logical, LogicalKey::Left | LogicalKey::Right) && pressed {
                    self.desktop.navigate(move |shell| shell.on_key(logical, modifiers, repeat, pressed));
                } else {
                    self.desktop.send(move |shell| shell.on_key(logical, modifiers, repeat, pressed));
                }
            }
            WindowEvent::Focused(false) => {
                self.press = None;
                self.pressed_target = None;
                self.pressed_key = None;
                self.last_click = None;
                self.modifiers = ModifiersState::empty();
                self.dragging = false;
                self.desktop.invalidate_input();
                self.cursor_inside = false;
                self.clear_hover();
            }
            WindowEvent::MouseWheel { delta, .. } => {
                let lines = match delta {
                    MouseScrollDelta::LineDelta(_, y) => {
                        if y > 0.0 {
                            -1
                        } else if y < 0.0 {
                            1
                        } else {
                            0
                        }
                    }
                    MouseScrollDelta::PixelDelta(position) => {
                        if position.y > 0.0 {
                            -1
                        } else if position.y < 0.0 {
                            1
                        } else {
                            0
                        }
                    }
                };
                if lines != 0 {
                    self.press = None;
                    self.pressed_target = None;
                    self.last_click = None;
                    self.dragging = false;
                    self.invalidate_pointer_paint();
                    self.desktop.send(|shell| shell.cancel_pointer());
                    if self.desktop.frame.as_ref().is_some_and(|frame| frame.modal) {
                        self.desktop.send(move |shell| shell.scroll_trash(lines));
                    } else if self.desktop.frame.as_ref().is_some_and(|frame| frame.route == pickpick_core::AppRoute::Preview) {
                        let y = self.cursor.y / self.scale();
                        if y >= self.desktop.height() - 140.0 && y < self.desktop.height() - 52.0 {
                            self.desktop.navigate(move |shell| shell.scroll_film(lines));
                        }
                    } else if self.desktop.frame.as_ref().is_some_and(|frame| frame.route == pickpick_core::AppRoute::Groups) {
                        if let Some(gpu) = &self.gpu {
                            let scale = self.scale();
                            let size = gpu.window.inner_size();
                            let width = size.width as f64 / scale;

                            let dates = self.cursor.x / scale < pickpick_rules::library_sidebar_width(pickpick_rules::library_is_narrow(width));
                            self.desktop.send(move |shell| shell.scroll_groups(dates, lines));
                        }
                    }
                }
            }
            WindowEvent::CursorMoved { position, .. } => {
                let scale = self.scale();
                if let Some(start) = self.press {
                    self.dragging |= (position.x - start.x).hypot(position.y - start.y) >= 6.0 * scale;
                }
                if self.dragging && !matches!(self.pressed_target, Some(PointerTarget::Control(_)))
                    && self.desktop.frame.as_ref().is_some_and(|frame| !frame.modal && frame.zoom > 1.0) {
                    let dx = (position.x - self.cursor.x) / scale;
                    let dy = (position.y - self.cursor.y) / scale;
                    self.desktop.send(move |shell| { shell.canvas.pan_x += dx; shell.canvas.pan_y += dy; });
                }
                self.cursor = position;
                self.cursor_inside = true;
                if matches!(self.pressed_target, Some(PointerTarget::Control(_) | PointerTarget::CancelImport(_))) && (self.dragging || self.pressed_target != self.target_at(position)) {
                    self.pressed_target = None;
                    self.desktop.send(|shell| shell.cancel_pointer());
                    self.invalidate_pointer_paint();
                }
                self.update_hover();
            }
            WindowEvent::CursorLeft { .. } => {
                self.cursor_inside = false;
                self.press = None;
                self.pressed_target = None;
                self.desktop.invalidate_input();
                self.clear_hover();
            }
            WindowEvent::MouseInput { state, button, .. } => {
                if button == MouseButton::Left && state == ElementState::Pressed {
                    self.press = Some(self.cursor);
                    self.dragging = false;
                    self.pressed_key = None;
                    self.pressed_target = self.target_at(self.cursor);
                    if let Some(PointerTarget::Control(id)) = self.pressed_target.clone() {
                        self.desktop.send(move |shell| shell.arm_pointer(id));
                    } else {
                        self.desktop.send(|shell| shell.cancel_pointer());
                    }
                    self.invalidate_pointer_paint();
                }
                if button == MouseButton::Left && state == ElementState::Released {
                    let cursor = self.cursor;
                    let target = self.pressed_target.take();
                    let valid = self.press.take().is_some() && !self.dragging && target.is_some() && target == self.target_at(cursor);
                    self.dragging = false;
                    self.invalidate_pointer_paint();
                    if valid {
                        self.finish_click(cursor, target.expect("matched pointer target"));
                    } else {
                        self.last_click = None;
                        self.desktop.send(|shell| shell.cancel_pointer());
                    }
                }
            }
            WindowEvent::HoveredFile(_) => {
                if self.desktop.frame.as_ref().is_some_and(|frame| frame.route == pickpick_core::AppRoute::Home && !frame.modal) {
                    self.hover = Some(PointerTarget::Control(crate::session::ControlId::OpenFolder));
                    self.invalidate_pointer_paint();
                }
            }
            WindowEvent::HoveredFileCancelled => self.clear_hover(),
            WindowEvent::DroppedFile(path) => { self.clear_hover(); self.dropped_paths.push(path); },
            WindowEvent::RedrawRequested => self.redraw(event_loop),
            WindowEvent::Occluded(false) | WindowEvent::Focused(true) => {
                if let Some(gpu) = &self.gpu { gpu.window.request_redraw(); }
            }
            WindowEvent::Resized(_) | WindowEvent::ScaleFactorChanged { .. } => {
                if let Some(gpu) = &mut self.gpu {
                    let size = gpu.window.inner_size();
                    if size.width > 0 && size.height > 0 {
                        gpu.config.width = size.width;
                        gpu.config.height = size.height;
                        gpu.surface.configure(&gpu.device, &gpu.config);
                        let scale = gpu.window.scale_factor();
                        self.desktop.resize(size.width as f64 / scale, size.height as f64 / scale);
                        gpu.window.request_redraw();
                    }
                }
            }
            _ => {}
        }

    }

    fn about_to_wait(&mut self, _event_loop: &ActiveEventLoop) {
        // Winit emits one DroppedFile per item within the Windows OLE Drop callback.
        // The event loop's wait boundary follows the whole callback.
        match self.dropped_paths.len() {
            0 => {},
            1 => self.desktop.drop_folder(self.dropped_paths.pop().expect("one dropped path")),
            _ => self.desktop.drop_folders(std::mem::take(&mut self.dropped_paths)),
        }
    }
}

impl App {
    fn invalidate_pointer_paint(&mut self) {
        self.pointer_revision = self.pointer_revision.wrapping_add(1);
        if let Some(gpu) = &self.gpu { gpu.window.request_redraw(); }
    }

    fn clear_hover(&mut self) {
        self.hover = None;
        self.invalidate_pointer_paint();
    }

    fn update_hover(&mut self) {
        let next = self.cursor_inside.then(|| self.target_at(self.cursor)).flatten()
            .filter(|target| matches!(target, PointerTarget::Control(_) | PointerTarget::CancelImport(_)));
        if next != self.hover {
            self.hover = next;
            self.invalidate_pointer_paint();
        }
    }

    fn scale(&self) -> f64 {
        self.gpu.as_ref().map(|gpu| gpu.window.scale_factor()).unwrap_or(1.0)
    }

    fn target_at(&self, position: PhysicalPosition<f64>) -> Option<PointerTarget> {
        let scale = self.scale();
        let x = position.x / scale;
        let y = position.y / scale;
        let frame = self.desktop.frame.as_ref()?;
        if frame.size != (self.desktop.width(), self.desktop.height()) || frame.waiting_for_present { return None; }
        let list = &frame.list;
        if frame.busy {
            return list.active_hits().iter().any(|hit| hit.id == crate::session::ControlId::CancelDialog
                && contains(hit.x, hit.y, hit.width, hit.height, x, y)).then_some(PointerTarget::CancelImport(frame.serial));
        }
        if let Some(hit) = list.active_hits().iter().rev().find(|hit| contains(hit.x, hit.y, hit.width, hit.height, x, y)) {
            if hit.id == crate::session::ControlId::Back && list.buttons.iter().any(|button| button.style == ButtonStyle::Disabled && contains(button.hit.x, button.hit.y, button.hit.width, button.hit.height, x, y)) { return None; }
            return Some(PointerTarget::Control(hit.id.clone()));
        }
        if !frame.modal {
            if let Some(key) = photo_at(frame, list, x, y) {
                return Some(PointerTarget::Photo(key));
            }
        }
        Some(PointerTarget::Blank)
    }

    fn finish_click(&mut self, position: PhysicalPosition<f64>, target: PointerTarget) {
        match target {
            PointerTarget::Control(id) => {
                self.last_click = None;
                self.desktop.send(move |shell| { shell.release_pointer(Some(id)); });
            }
            PointerTarget::CancelImport(serial) => {
                self.last_click = None;
                self.desktop.cancel_import(serial);
            }
            PointerTarget::Photo(key) => {
                let scale = self.scale();
                let now = Instant::now();
                if self.last_click.as_ref().is_some_and(|(when, where_at, previous)| {
                    previous == &key && (position.x - where_at.x).hypot(position.y - where_at.y) < 6.0 * scale
                        && now.duration_since(*when).as_millis() < 400
                }) {
                    self.last_click = None;
                    self.desktop.send(move |shell| shell.on_canvas_double_click(&key.photo_id));
                } else {
                    self.last_click = Some((now, position, key));
                }
            }
            PointerTarget::Blank => {
                self.last_click = None;
                self.desktop.send(|shell| shell.on_blank());
            }
        }
    }

    fn redraw(&mut self, event_loop: &ActiveEventLoop) {
        let Some(gpu) = self.gpu.as_ref() else {
            return;
        };
        let size = gpu.window.inner_size();
        if size.width == 0 || size.height == 0 {
            return;
        }
        let scale = gpu.window.scale_factor();
        let dip_w = size.width as f64 / scale;
        let dip_h = size.height as f64 / scale;
        self.desktop.resize(dip_w, dip_h);
        self.desktop.refresh();
        let Some(render) = self.desktop.frame.as_ref() else { return; };
        if render.size != (dip_w, dip_h) && !render.waiting_for_present { return; }
        let gpu = self.gpu.as_ref().expect("gpu");
        let mut resident = 0u64;
        let mut upload = 0u64;
        for index in 0..2 {
            let slot = &render.slots[index];
            let stamp = texture_stamp(slot);
            if stamp.is_none() || !matches!(render.route, pickpick_core::AppRoute::Preview | pickpick_core::AppRoute::Review) {
                self.photo_textures[index] = None;
                self.photo_stamps[index] = None;
                continue;
            }
            let bytes = slot.rgba.as_ref().map_or(0, |pixels| pixels.len() as u64);
            resident = resident.saturating_add(bytes);
            if resident > pickpick_rules::BudgetLimits::current().visible_bytes {
                self.photo_textures[index] = None;
                self.photo_stamps[index] = None;
                self.desktop.texture_error(index, slot.pixel_version, "可见纹理超过 1024 MiB 显存额度".to_string());
                continue;
            }
            if self.photo_stamps[index] == stamp && self.photo_textures[index].is_some() { continue; }
            upload = upload.saturating_add(bytes);
            if upload > pickpick_rules::BudgetLimits::current().main_bytes {
                self.photo_textures[index] = None;
                self.photo_stamps[index] = None;
                self.desktop.texture_error(index, slot.pixel_version, "本帧上传超过 1024 MiB 额度".to_string());
                continue;
            }
            self.photo_textures[index] = None;
            self.photo_stamps[index] = None;
            match upload_photo(&gpu.device, &gpu.queue, slot.rgba.as_deref().map_or(&[][..], Vec::as_slice), slot.width, slot.height) {
                Ok(texture) => {
                    self.photo_textures[index] = Some(texture);
                    self.photo_stamps[index] = stamp;
                }
                Err(message) => {
                    self.desktop.texture_error(index, slot.pixel_version, message);
                }
            }
        }
        let list = &render.list;
        let overlay_stamp = (self.desktop.overlay_revision(), size.width, size.height, scale.to_bits());
        if self.overlay_stamp != Some(overlay_stamp) || self.painted_pointer_revision != self.pointer_revision {
            let mut painted = list.clone();
            let buttons = if !painted.sheet_hits.is_empty() { &mut painted.sheet_buttons } else if painted.modal { &mut painted.overlay_buttons } else { &mut painted.buttons };
            for button in buttons {
                let target = if render.busy {
                    PointerTarget::CancelImport(render.serial)
                } else {
                    PointerTarget::Control(button.hit.id.clone())
                };
                button.hovered = self.hover.as_ref() == Some(&target);
                button.pressed = button.hovered && self.pressed_target.as_ref() == Some(&target);
            }
            raster_into(&mut self.overlay_pixels, &painted, size.width, size.height, scale, &mut self.font_system, &mut self.swash);
            if let Some(texture) = self.overlay_texture.as_ref().filter(|texture| texture.width() == size.width && texture.height() == size.height) {
                write_rgba(&gpu.queue, texture, &self.overlay_pixels, size.width, size.height);
            } else {
                self.overlay_texture = Some(upload_texture(&gpu.device, &gpu.queue, &self.overlay_pixels, size.width, size.height));
            }
            self.overlay_stamp = Some(overlay_stamp);
            self.painted_pointer_revision = self.pointer_revision;
        }
        let photos = std::mem::take(&mut self.photo_textures);
        let gpu = self.gpu.as_mut().expect("gpu");
        let frame = match gpu.surface.get_current_texture() {
            Ok(frame) => frame,
            Err(error) => {
                self.photo_textures = photos;
                if error == wgpu::SurfaceError::OutOfMemory {
                    self.desktop.shutdown();
                    event_loop.exit();
                } else {
                    gpu.surface.configure(&gpu.device, &gpu.config);
                    gpu.window.request_redraw();
                }
                return;
            }
        };
        let target = frame.texture.create_view(&wgpu::TextureViewDescriptor::default());
        let photo_views = [
            photos[0].as_ref().map(|texture| texture.create_view(&wgpu::TextureViewDescriptor::default())),
            photos[1].as_ref().map(|texture| texture.create_view(&wgpu::TextureViewDescriptor::default())),
        ];
        let mut encoder = gpu.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("pickpick") });
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("pickpick"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &target,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(color_to_wgpu(crate::theme::BACKGROUND)),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: None,
                occlusion_query_set: None,
                timestamp_writes: None,
            });
            pass.set_pipeline(&gpu.pipeline);
            for (slot, view) in photo_views.iter().enumerate() {
                let Some(view) = view else { continue };
                let Some(photo) = list.photos.iter().find(|photo| photo.slot == slot) else { continue };
                let Some(hole) = list.holes.get(slot).or(list.holes.first()) else { continue };
                let scissor = clip_rect(hole, size.width, size.height, scale);
                if scissor.2 == 0 || scissor.3 == 0 {
                    continue;
                }
                pass.set_scissor_rect(scissor.0, scissor.1, scissor.2, scissor.3);
                let bind = texture_bind(gpu, view);
                pass.set_bind_group(0, &bind, &[]);
                let buffer = quad_buffer(gpu, photo.x, photo.y, photo.width, photo.height, photo.rotation, dip_w, dip_h, scale);
                pass.set_vertex_buffer(0, buffer.slice(..));
                pass.draw(0..6, 0..1);
            }
            pass.set_scissor_rect(0, 0, size.width, size.height);
            let overlay_view = self.overlay_texture.as_ref().expect("overlay texture").create_view(&wgpu::TextureViewDescriptor::default());
            let bind = texture_bind(gpu, &overlay_view);
            pass.set_bind_group(0, &bind, &[]);
            let buffer = quad_buffer(gpu, 0.0, 0.0, dip_w, dip_h, 0, dip_w, dip_h, scale);
            pass.set_vertex_buffer(0, buffer.slice(..));
            pass.draw(0..6, 0..1);
        }
        gpu.queue.submit(Some(encoder.finish()));
        frame.present();
        self.desktop.presented();
        self.photo_textures = photos;
    }
}

impl Gpu {
    fn new(event_loop: &ActiveEventLoop) -> Result<Self, String> {
        let icon = Icon::from_resource(1, None).map_err(|error| error.to_string())?;
        let attributes = Window::default_attributes()
            .with_window_icon(Some(icon.clone()))
            .with_taskbar_icon(Some(icon))
            .with_title("pickpick")
            .with_inner_size(LogicalSize::new(INITIAL_WIDTH, INITIAL_HEIGHT))
            .with_min_inner_size(LogicalSize::new(MIN_WIDTH, MIN_HEIGHT))
            .with_theme(Some(Theme::Light));
        let window = Arc::new(event_loop.create_window(attributes).map_err(|error| error.to_string())?);
        let instance = wgpu::Instance::default();
        let surface = instance.create_surface(window.clone()).map_err(|error| error.to_string())?;
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::LowPower,
            compatible_surface: Some(&surface),
            force_fallback_adapter: false,
        }))
        .ok_or_else(|| "没有可用的图形适配器".to_string())?;
        let (device, queue) = pollster::block_on(adapter.request_device(
            &wgpu::DeviceDescriptor {
                label: Some("pickpick"),
                required_features: wgpu::Features::empty(),
                required_limits: wgpu::Limits { max_texture_dimension_2d: adapter.limits().max_texture_dimension_2d, ..wgpu::Limits::default() },
                memory_hints: wgpu::MemoryHints::default(),
            },
            None,
        ))
        .map_err(|error| error.to_string())?;
        let caps = surface.get_capabilities(&adapter);
        let format = caps
            .formats
            .iter()
            .copied()
            .find(|format| !format.is_srgb())
            .unwrap_or(caps.formats[0]);
        let size = window.inner_size();
        let config = wgpu::SurfaceConfiguration {
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
            format,
            width: size.width.max(1),
            height: size.height.max(1),
            present_mode: caps.present_modes[0],
            alpha_mode: caps.alpha_modes[0],
            view_formats: Vec::new(),
            desired_maximum_frame_latency: 2,
        };
        surface.configure(&device, &config);
        let bind_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("tex"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });
        let shader = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("tex"),
            source: wgpu::ShaderSource::Wgsl(SHADER.into()),
        });
        let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("tex"),
            bind_group_layouts: &[&bind_layout],
            push_constant_ranges: &[],
        });
        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("tex"),
            layout: Some(&pipeline_layout),
            vertex: wgpu::VertexState {
                module: &shader,
                entry_point: Some("vs"),
                buffers: &[wgpu::VertexBufferLayout {
                    array_stride: 16,
                    step_mode: wgpu::VertexStepMode::Vertex,
                    attributes: &wgpu::vertex_attr_array![0 => Float32x2, 1 => Float32x2],
                }],
                compilation_options: Default::default(),
            },
            fragment: Some(wgpu::FragmentState {
                module: &shader,
                entry_point: Some("fs"),
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend: Some(wgpu::BlendState::ALPHA_BLENDING),
                    write_mask: wgpu::ColorWrites::ALL,
                })],
                compilation_options: Default::default(),
            }),
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            multiview: None,
            cache: None,
        });
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });
        Ok(Self {
            window,
            surface,
            device,
            queue,
            config,
            pipeline,
            sampler,
            bind_layout,
        })
    }
}

fn texture_bind(gpu: &Gpu, view: &wgpu::TextureView) -> wgpu::BindGroup {
    gpu.device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: None,
        layout: &gpu.bind_layout,
        entries: &[
            wgpu::BindGroupEntry {
                binding: 0,
                resource: wgpu::BindingResource::TextureView(view),
            },
            wgpu::BindGroupEntry {
                binding: 1,
                resource: wgpu::BindingResource::Sampler(&gpu.sampler),
            },
        ],
    })
}

fn quad_buffer(
    gpu: &Gpu,
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    rotation: i32,
    dip_w: f64,
    dip_h: f64,
    scale: f64,
) -> wgpu::Buffer {
    let left = (x * scale / (dip_w * scale) * 2.0 - 1.0) as f32;
    let right = ((x + width) * scale / (dip_w * scale) * 2.0 - 1.0) as f32;
    let top = (1.0 - y * scale / (dip_h * scale) * 2.0) as f32;
    let bottom = (1.0 - (y + height) * scale / (dip_h * scale) * 2.0) as f32;
    let (u0, v0, u1, v1, u2, v2, u3, v3) = rotated_uv(rotation);
    let data: [f32; 24] = [
        left, top, u0, v0, right, top, u1, v1, right, bottom, u2, v2, left, top, u0, v0, right, bottom, u2, v2, left,
        bottom, u3, v3,
    ];
    gpu.device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: None,
        contents: &f32_bytes(&data),
        usage: wgpu::BufferUsages::VERTEX,
    })
}

fn rotated_uv(rotation: i32) -> (f32, f32, f32, f32, f32, f32, f32, f32) {
    match rotation.rem_euclid(360) {
        90 => (0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 1.0, 1.0),
        180 => (1.0, 1.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0),
        270 => (1.0, 0.0, 1.0, 1.0, 0.0, 1.0, 0.0, 0.0),
        _ => (0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0),
    }
}

fn f32_bytes(data: &[f32; 24]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(data.len() * 4);
    for value in data {
        bytes.extend_from_slice(&value.to_le_bytes());
    }
    bytes
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TextureStamp {
    key: OriginalRequestKey,
    pixel_version: u64,
}

pub fn texture_stamp(slot: &TextureSlot) -> Option<TextureStamp> {
    slot.rgba.as_ref()?;
    Some(TextureStamp { key: slot.key.clone()?, pixel_version: slot.pixel_version })
}

pub fn upload_photo(device: &wgpu::Device, queue: &wgpu::Queue, rgba: &[u8], width: u32, height: u32) -> Result<wgpu::Texture, String> {
    if rgba_len(width, height) != Some(rgba.len()) { return Err("图像像素尺寸无效".to_string()); }
    let limit = device.limits().max_texture_dimension_2d;
    let scaled;
    let (rgba, width, height) = if width.max(height) > limit {
        scaled = resize_rgba(rgba, width, height, limit)?;
        (scaled.2.as_slice(), scaled.0, scaled.1)
    } else {
        (rgba, width, height)
    };
    device.push_error_scope(wgpu::ErrorFilter::OutOfMemory);
    device.push_error_scope(wgpu::ErrorFilter::Validation);
    let texture = upload_texture(device, queue, rgba, width, height);
    let validation = pollster::block_on(device.pop_error_scope());
    let memory = pollster::block_on(device.pop_error_scope());
    if let Some(error) = validation.or(memory) {
        return Err(format!("图像上传失败：{error}"));
    }
    Ok(texture)
}

fn upload_texture(device: &wgpu::Device, queue: &wgpu::Queue, rgba: &[u8], width: u32, height: u32) -> wgpu::Texture {
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("photo"),
        size: wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    write_rgba(queue, &texture, rgba, width, height);
    texture
}

fn write_rgba(queue: &wgpu::Queue, texture: &wgpu::Texture, rgba: &[u8], width: u32, height: u32) {
    queue.write_texture(
        wgpu::ImageCopyTexture { texture, mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
        rgba,
        wgpu::ImageDataLayout { offset: 0, bytes_per_row: Some(width * 4), rows_per_image: Some(height) },
        wgpu::Extent3d { width, height, depth_or_array_layers: 1 },
    );
}

fn clip_rect(hole: &crate::present::RectCmd, width: u32, height: u32, scale: f64) -> (u32, u32, u32, u32) {
    let x = (hole.x * scale).round().max(0.0) as u32;
    let y = (hole.y * scale).round().max(0.0) as u32;
    let w = (hole.width * scale).round().max(0.0) as u32;
    let h = (hole.height * scale).round().max(0.0) as u32;
    let x = x.min(width);
    let y = y.min(height);
    let w = w.min(width.saturating_sub(x));
    let h = h.min(height.saturating_sub(y));
    (x, y, w, h)
}

fn color_to_wgpu(color: Srgb) -> wgpu::Color {
    wgpu::Color {
        r: f64::from(color.red) / 255.0,
        g: f64::from(color.green) / 255.0,
        b: f64::from(color.blue) / 255.0,
        a: f64::from(color.alpha) / 255.0,
    }
}

fn raster_into(
    pixels: &mut Vec<u8>,
    list: &DisplayList,
    width: u32,
    height: u32,
    scale: f64,
    font_system: &mut FontSystem,
    swash: &mut SwashCache,
) {
    pixels.resize(width as usize * height as usize * 4, 0);
    pixels.fill(0);
    for rect in &list.rects {
        fill_rect(pixels, width, height, scale, rect.x, rect.y, rect.width, rect.height, rect.color);
    }
    for hole in &list.holes {
        clear_canvas_hole(pixels, width, height, scale, hole);
    }
    for thumb in list.thumbnails.iter().filter(|thumb| !thumb.overlay) {
        if let Some(Ok(image)) = &thumb.value {
            let aspect = f64::from(image.width) / f64::from(image.height);
            let sparse = thumb.sparse && pickpick_rules::normal_card_uses_sparse_fill(thumb.width, thumb.height, aspect);
            blit_rgba_region(pixels, width, height, scale, thumb.x, thumb.y, thumb.width, thumb.height,
                image.width, image.height, &image.rgba, true);
            if sparse {
                fill_rect(pixels, width, height, scale, thumb.x, thumb.y, thumb.width, thumb.height, Srgb::rgb(0x000000).with_alpha(115));
                let factor = (thumb.width / f64::from(image.width)).min(thumb.height / f64::from(image.height));
                let (w, h) = (f64::from(image.width) * factor, f64::from(image.height) * factor);
                blit_rgba(pixels, width, height, scale, thumb.x + (thumb.width - w)/2.0, thumb.y + (thumb.height - h)/2.0, w, h, image.width, image.height, &image.rgba);
            }
        }
    }
    for histogram in &list.histograms {
        let (box_w, box_h) = crate::canvas::histogram_box();
        fill_rect(pixels, width, height, scale, histogram.x, histogram.y, box_w, box_h, Srgb::rgb(0x101820).with_alpha(200));
        for part in [0.25, 0.5, 0.75] {
            fill_rect(pixels, width, height, scale, histogram.x + 6.0 + (box_w - 12.0) * part, histogram.y + 20.0, 0.5, box_h - 26.0, Srgb::rgb(0xFFFFFF).with_alpha(45));
        }
        draw_curve(pixels, width, height, scale, histogram.x, histogram.y, box_w, box_h, &histogram.red, Srgb::rgb(0xFF6666));
        draw_curve(pixels, width, height, scale, histogram.x, histogram.y, box_w, box_h, &histogram.green, Srgb::rgb(0x168058));
        draw_curve(pixels, width, height, scale, histogram.x, histogram.y, box_w, box_h, &histogram.blue, Srgb::rgb(0x1769ED));
    }
    for button in &list.buttons { draw_button(pixels, width, height, scale, button); }
    for icon in &list.icons {
        draw_icon(pixels, width, height, scale, icon.kind, icon.x, icon.y, icon.size, icon.color);
    }
    for text in &list.texts {
        draw_text(pixels, width, height, scale, font_system, swash, text);
    }
    for rect in &list.overlay_rects {
        fill_rect(pixels, width, height, scale, rect.x, rect.y, rect.width, rect.height, rect.color);
    }
    for button in &list.overlay_buttons { draw_button(pixels, width, height, scale, button); }
    for thumb in list.thumbnails.iter().filter(|thumb| thumb.overlay) {
        if let Some(Ok(image)) = &thumb.value {
            let aspect = f64::from(image.width) / f64::from(image.height);
            let sparse = thumb.sparse && pickpick_rules::normal_card_uses_sparse_fill(thumb.width, thumb.height, aspect);
            blit_rgba_region(pixels, width, height, scale, thumb.x, thumb.y, thumb.width, thumb.height,
                image.width, image.height, &image.rgba, true);
            if sparse {
                fill_rect(pixels, width, height, scale, thumb.x, thumb.y, thumb.width, thumb.height, Srgb::rgb(0x000000).with_alpha(115));
                let factor = (thumb.width / f64::from(image.width)).min(thumb.height / f64::from(image.height));
                let (w, h) = (f64::from(image.width) * factor, f64::from(image.height) * factor);
                blit_rgba(pixels, width, height, scale, thumb.x + (thumb.width - w)/2.0, thumb.y + (thumb.height - h)/2.0, w, h, image.width, image.height, &image.rgba);
            }
        }
    }
    for text in &list.overlay_texts {
        draw_text(pixels, width, height, scale, font_system, swash, text);
    }
    for rect in &list.sheet_rects {
        fill_rect(pixels, width, height, scale, rect.x, rect.y, rect.width, rect.height, rect.color);
    }
    for button in &list.sheet_buttons { draw_button(pixels, width, height, scale, button); }
    if let Some(thumb) = &list.review_thumb {
        blit_thumb(pixels, width, height, scale, thumb);
    }
    for text in &list.sheet_texts {
        draw_text(pixels, width, height, scale, font_system, swash, text);
    }
}

fn draw_button(pixels: &mut [u8], width: u32, height: u32, scale: f64, button: &ButtonCmd) {
    use crate::theme::{ACCENT, BACKGROUND, DIVIDER, SELECTED, SURFACE};
    let (fill, edge) = match button.style {
        ButtonStyle::Checkbox { locked: true, .. } => (BACKGROUND, DIVIDER),
        ButtonStyle::Checkbox { checked: true, .. } => (ACCENT, ACCENT),
        ButtonStyle::Checkbox { .. } => (SURFACE, if button.hovered { ACCENT } else { crate::theme::SECONDARY }),
        ButtonStyle::Quiet if !button.hovered => return,
        ButtonStyle::Quiet => (BACKGROUND, BACKGROUND),
        ButtonStyle::Primary => (if button.hovered { Srgb::rgb(0x105BD4) } else { ACCENT }, ACCENT),
        ButtonStyle::Selected => (SELECTED, ACCENT),
        ButtonStyle::Destructive => (if button.hovered { Srgb::rgb(0xA32121) } else { crate::theme::DELETE_TEXT }, crate::theme::DELETE_TEXT),
        ButtonStyle::Danger => (if button.hovered { Srgb::rgb(0xFFE4E3) } else { Srgb::rgb(0xFFF2F1) }, Srgb::rgb(0xE39B9B)),
        ButtonStyle::Disabled => (BACKGROUND, DIVIDER),
        ButtonStyle::Card | ButtonStyle::DropZone => (if button.hovered { SELECTED } else { SURFACE }, if button.hovered { ACCENT } else { DIVIDER }),
        ButtonStyle::Standard => (if button.hovered { BACKGROUND } else { SURFACE }, if button.hovered { Srgb::rgb(0xA8B2C2) } else { DIVIDER }),
    };
    let fill = if button.pressed { if button.style == ButtonStyle::Primary { Srgb::rgb(0x0D4DAF) } else if button.style == ButtonStyle::Destructive { Srgb::rgb(0x862020) } else { Srgb::rgb(0xD6E0F0) } } else { fill };
    let hit = &button.hit;
    let (x, y, w, h, radius) = if matches!(button.style, ButtonStyle::Checkbox { .. }) {
        ((hit.x + 11.0) * scale, (hit.y + hit.height / 2.0 - 10.0) * scale, 20.0 * scale, 20.0 * scale, 4.0 * scale)
    } else {
        let radius = if matches!(button.style, ButtonStyle::Card | ButtonStyle::DropZone) { 14.0 } else { 8.0 };
        (hit.x * scale, hit.y * scale, hit.width * scale, hit.height * scale, radius * scale)
    };
    for py in (y.floor() as i32).max(0)..((y+h).ceil() as i32).min(height as i32) {
        for px in (x.floor() as i32).max(0)..((x+w).ceil() as i32).min(width as i32) {
            let dx = (px as f64 + 0.5 - x - w / 2.0).abs() - w / 2.0 + radius;
            let dy = (py as f64 + 0.5 - y - h / 2.0).abs() - h / 2.0 + radius;
            let distance = dx.max(0.0).hypot(dy.max(0.0)) + dx.max(dy).min(0.0) - radius;
            let coverage = (0.5 - distance).clamp(0.0, 1.0);
            let dash = button.style != ButtonStyle::DropZone || ((px as f64 + py as f64) / (6.0 * scale)).floor() as i64 % 2 == 0;
            let color = if distance > -scale && dash { edge } else { fill };
            blend(pixels, width, px as u32, py as u32, color.with_alpha((coverage * 255.0).round() as u8));
        }
    }
    if let ButtonStyle::Checkbox { checked: true, locked: false } = button.style {
        line(pixels, width, height, x + 4.5 * scale, y + 10.0 * scale, x + 8.5 * scale, y + 14.0 * scale, 2.2 * scale, SURFACE);
        line(pixels, width, height, x + 8.5 * scale, y + 14.0 * scale, x + 15.5 * scale, y + 6.0 * scale, 2.2 * scale, SURFACE);
    }
}

fn blit_thumb(pixels: &mut [u8], width: u32, height: u32, scale: f64, thumb: &crate::present::ReviewThumbCmd) {
    if thumb.photo_id.is_empty() || thumb.rgba.len() < 4 || thumb.width <= 0.0 || thumb.height <= 0.0 || thumb.source_width == 0 || thumb.source_height == 0 {
        return;
    }
    let _ = thumb.failure.as_str();
    blit_rgba(pixels, width, height, scale, thumb.x, thumb.y, thumb.width, thumb.height, thumb.source_width, thumb.source_height, &thumb.rgba);
}

fn blit_rgba(pixels: &mut [u8], width: u32, height: u32, scale: f64, x: f64, y: f64, w: f64, h: f64,
             source_width: u32, source_height: u32, rgba: &[u8]) {
    blit_rgba_region(pixels, width, height, scale, x, y, w, h, source_width, source_height, rgba, false);
}

fn blit_rgba_region(pixels: &mut [u8], width: u32, height: u32, scale: f64, x: f64, y: f64, w: f64, h: f64,
                    source_width: u32, source_height: u32, rgba: &[u8], crop: bool) {
    if w <= 0.0 || h <= 0.0 || rgba_len(source_width, source_height) != Some(rgba.len()) { return; }
    let source_w = source_width as usize;
    let source_h = source_height as usize;
    let aspect = source_width as f64 / source_height as f64;
    let target = w / h;
    let (u_span, v_span) = if crop && aspect > target { (target / aspect, 1.0) } else if crop { (1.0, aspect / target) } else { (1.0, 1.0) };
    let x0 = (x * scale).floor() as i32;
    let y0 = (y * scale).floor() as i32;
    let x1 = ((x + w) * scale).ceil() as i32;
    let y1 = ((y + h) * scale).ceil() as i32;
    for py in y0..y1 {
        if py < 0 || py as u32 >= height {
            continue;
        }
        let v = (0.5 + (((py - y0) as f64 + 0.5) / (y1 - y0).max(1) as f64 - 0.5) * v_span) * source_h as f64;
        let sy = (v as usize).min(source_h - 1);
        for px in x0..x1 {
            if px < 0 || px as u32 >= width {
                continue;
            }
            let u = (0.5 + (((px - x0) as f64 + 0.5) / (x1 - x0).max(1) as f64 - 0.5) * u_span) * source_w as f64;
            let sx = (u as usize).min(source_w - 1);
            let index = (sy * source_w + sx) * 4;
            if index + 3 >= rgba.len() {
                continue;
            }
            blend(
                pixels,
                width,
                px as u32,
                py as u32,
                Srgb {
                    red: rgba[index],
                    green: rgba[index + 1],
                    blue: rgba[index + 2],
                    alpha: rgba[index + 3],
                },
            );
        }
    }
}

fn fill_rect(pixels: &mut [u8], width: u32, height: u32, scale: f64, x: f64, y: f64, w: f64, h: f64, color: Srgb) {
    let x0 = (x * scale).floor() as i32;
    let y0 = (y * scale).floor() as i32;
    let x1 = ((x + w) * scale).ceil() as i32;
    let y1 = ((y + h) * scale).ceil() as i32;
    for py in y0..y1 {
        if py < 0 || py as u32 >= height {
            continue;
        }
        for px in x0..x1 {
            if px < 0 || px as u32 >= width {
                continue;
            }
            blend(pixels, width, px as u32, py as u32, color);
        }
    }
}

// Only photo canvases cut through the overlay. Zero glyph coverage must leave its background intact.
fn clear_canvas_hole(pixels: &mut [u8], width: u32, height: u32, scale: f64, hole: &crate::present::RectCmd) {
    let left = ((hole.x * scale).floor() as u32).min(width);
    let top = ((hole.y * scale).floor() as u32).min(height);
    let right = (((hole.x + hole.width) * scale).ceil() as u32).min(width);
    let bottom = (((hole.y + hole.height) * scale).ceil() as u32).min(height);
    for y in top..bottom {
        for x in left..right {
            pixels[(y as usize * width as usize + x as usize) * 4 + 3] = 0;
        }
    }
}

fn blend(pixels: &mut [u8], width: u32, x: u32, y: u32, color: Srgb) {
    if color.alpha == 0 {
        return;
    }
    let index = ((y as usize * width as usize) + x as usize) * 4;
    if index + 3 >= pixels.len() {
        return;
    }
    if color.alpha == 255 {
        pixels[index] = color.red;
        pixels[index + 1] = color.green;
        pixels[index + 2] = color.blue;
        pixels[index + 3] = 255;
        return;
    }
    let alpha = f32::from(color.alpha) / 255.0;
    for channel in 0..3 {
        let src = f32::from([color.red, color.green, color.blue][channel]);
        let dst = f32::from(pixels[index + channel]);
        pixels[index + channel] = (src * alpha + dst * (1.0 - alpha)).round() as u8;
    }
    pixels[index + 3] = 255;
}

fn draw_curve(
    pixels: &mut [u8],
    width: u32,
    height: u32,
    scale: f64,
    x: f64,
    y: f64,
    box_w: f64,
    box_h: f64,
    samples: &[f32; 256],
    color: Srgb,
) {
    let stroke = (1.1 * scale).max(1.0);
    for index in 1..256 {
        let previous = samples[index - 1].clamp(0.0, 1.0) as f64;
        let current = samples[index].clamp(0.0, 1.0) as f64;
        let x0 = x + 6.0 + (box_w - 12.0) * (index - 1) as f64 / 255.0;
        let x1 = x + 6.0 + (box_w - 12.0) * index as f64 / 255.0;
        let bottom = y + box_h - 6.0;
        let y0 = bottom - previous * (box_h - 26.0);
        let y1 = bottom - current * (box_h - 26.0);
        fill_rect(pixels, width, height, scale, x0, y0, x1 - x0, bottom - y0, color.with_alpha(20));
        line(pixels, width, height, x0 * scale, y0 * scale, x1 * scale, y1 * scale, stroke, color);
    }
}

fn draw_icon(pixels: &mut [u8], width: u32, height: u32, scale: f64, kind: IconKind, x: f64, y: f64, size: f64, color: Srgb) {
    let stroke = (crate::theme::ICON_STROKE * scale).max(1.0);
    let x0 = x * scale;
    let y0 = y * scale;
    let s = size * scale;
    match kind {
        IconKind::Brand => {
            static ARTWORK: std::sync::OnceLock<Option<crate::canvas::RgbaImage>> = std::sync::OnceLock::new();
            let image = ARTWORK.get_or_init(|| {
                let icon = include_bytes!("../../../resources/appIcon.ico");
                let length = u32::from_le_bytes(icon[14..18].try_into().ok()?) as usize;
                let offset = u32::from_le_bytes(icon[18..22].try_into().ok()?) as usize;
                let (image, _) = pickpick_ffi::decode_still_bytes(icon.get(offset..offset + length)?).ok()?;
                Some(crate::canvas::rgb_to_rgba(image))
            });
            if let Some(image) = image {
                blit_rgba(pixels, width, height, scale, x, y, size, size, image.width, image.height, &image.rgba);
                return;
            }
            let outline = |pixels: &mut [u8], pts: &[(f64,f64)], ink| {
                for pair in pts.windows(2) { line(pixels,width,height,x0+s*pair[0].0,y0+s*pair[0].1,x0+s*pair[1].0,y0+s*pair[1].1,stroke,ink); }
            };
            outline(pixels, &[(0.07,0.18),(0.68,0.07),(0.78,0.69),(0.18,0.8),(0.07,0.18)], color);
            fill_rect(pixels,width,height,scale,x+size*0.29,y+size*0.25,size*0.63,size*0.63,color);
            outline(pixels, &[(0.42,0.56),(0.55,0.69),(0.79,0.41)], crate::theme::SURFACE);
        }
    }
}

fn line(pixels: &mut [u8], width: u32, height: u32, x0: f64, y0: f64, x1: f64, y1: f64, stroke: f64, color: Srgb) {
    let radius = stroke * 0.5;
    let dx = x1 - x0;
    let dy = y1 - y0;
    let length_squared = dx * dx + dy * dy;
    for py in ((y0.min(y1) - radius - 1.0).floor() as i32).max(0)..((y0.max(y1) + radius + 1.0).ceil() as i32).min(height as i32) {
        for px in ((x0.min(x1) - radius - 1.0).floor() as i32).max(0)..((x0.max(x1) + radius + 1.0).ceil() as i32).min(width as i32) {
            let (x, y) = (px as f64 + 0.5 - x0, py as f64 + 0.5 - y0);
            let t = ((x * dx + y * dy) / length_squared.max(f64::EPSILON)).clamp(0.0, 1.0);
            let coverage = (radius + 0.5 - (x - t * dx).hypot(y - t * dy)).clamp(0.0, 1.0);
            blend(pixels, width, px as u32, py as u32, color.with_alpha((coverage * f64::from(color.alpha)).round() as u8));
        }
    }
}

fn draw_text(
    pixels: &mut [u8],
    width: u32,
    height: u32,
    scale: f64,
    font_system: &mut FontSystem,
    swash: &mut SwashCache,
    text: &crate::present::TextCmd,
) {
    let font_px = text.size * scale as f32;
    let metrics = Metrics::new(font_px, (font_px * 1.25).ceil());
    let mut buffer = Buffer::new(font_system, metrics);
    buffer.set_wrap(font_system, Wrap::None);
    buffer.set_size(font_system, None, Some(height as f32));
    shape_text(&mut buffer, font_system, &text.text);
    if let Some(max_width) = text.max_width {
        let limit = (max_width * scale) as f32;
        if buffer.layout_runs().any(|run| run.line_w > limit) {
            // Measure the shortened line with the same shaping and font fallback as drawing.
            let ends: Vec<_> = text.text.char_indices().map(|(index, _)| index).collect();
            let mut low = 0;
            let mut high = ends.len();
            while low + 1 < high {
                let mid = (low + high) / 2;
                shape_text(&mut buffer, font_system, &format!("{}…", &text.text[..ends[mid]]));
                if buffer.layout_runs().all(|run| run.line_w <= limit) {
                    low = mid;
                } else {
                    high = mid;
                }
            }
            shape_text(&mut buffer, font_system, &format!("{}…", &text.text[..ends[low]]));
        }
    }
    let center_offset = if text.centered {
        let line_width = buffer.layout_runs().map(|run| run.line_w).fold(0.0_f32, f32::max) as f64;
        (text.max_width.unwrap_or(0.0) * scale - line_width).max(0.0) / 2.0
    } else { 0.0 };
    let x = (text.x * scale + center_offset).round() as i32;
    let y = (text.y * scale).round() as i32;
    let right = text.max_width.map_or(width as i32, |limit| ((text.x + limit) * scale).round() as i32).min(width as i32);
    let color = text.color;
    buffer.draw(font_system, swash, Color::rgba(color.red, color.green, color.blue, color.alpha), |glyph_x, glyph_y, w, h, glyph| {
        let origin_x = x + glyph_x;
        let origin_y = y + glyph_y;
        for row in 0..h {
            for col in 0..w {
                let px = origin_x + col as i32;
                let py = origin_y + row as i32;
                if px >= 0 && px < right && py >= 0 && (py as u32) < height {
                    blend(pixels, width, px as u32, py as u32, Srgb {
                        red: glyph.r(),
                        green: glyph.g(),
                        blue: glyph.b(),
                        alpha: glyph.a(),
                    });
                }
            }
        }
    });
}

fn shape_text(buffer: &mut Buffer, font_system: &mut FontSystem, text: &str) {
    let spans = split_runs(text).into_iter().map(|(chunk, cjk)| {
        let family = if cjk { Family::Name(FONT_CJK) } else { Family::Name(FONT_LATIN) };
        (chunk, Attrs::new().family(family))
    });
    buffer.set_rich_text(font_system, spans, Attrs::new().family(Family::Name(FONT_LATIN)), Shaping::Advanced);
}

fn split_runs(text: &str) -> Vec<(&str, bool)> {
    let mut runs = Vec::new();
    let mut start = 0;
    let mut chars = text.char_indices();
    let Some((_, first)) = chars.next() else {
        return runs;
    };
    let mut cjk = is_cjk(first);
    for (index, ch) in text.char_indices().skip(1) {
        let next = is_cjk(ch);
        if next != cjk {
            runs.push((&text[start..index], cjk));
            start = index;
            cjk = next;
        }
    }
    runs.push((&text[start..], cjk));
    runs
}

fn logical_key(key: &Key) -> LogicalKey {
    match key {
        Key::Named(NamedKey::Escape) => LogicalKey::Escape,
        Key::Named(NamedKey::Tab) => LogicalKey::Tab,
        Key::Named(NamedKey::Enter) => LogicalKey::Enter,
        Key::Named(NamedKey::Space) => LogicalKey::Space,
        Key::Named(NamedKey::Backspace) => LogicalKey::Backspace,
        Key::Named(NamedKey::Delete) => LogicalKey::Delete,
        Key::Named(NamedKey::ArrowLeft) => LogicalKey::Left,
        Key::Named(NamedKey::ArrowRight) => LogicalKey::Right,
        Key::Named(NamedKey::ArrowUp) => LogicalKey::Up,
        Key::Named(NamedKey::ArrowDown) => LogicalKey::Down,
        Key::Character(text) => text.chars().next().map(LogicalKey::Char).unwrap_or(LogicalKey::Other),
        _ => LogicalKey::Other,
    }
}

fn contains(x: f64, y: f64, width: f64, height: f64, px: f64, py: f64) -> bool {
    px >= x && py >= y && px < x + width && py < y + height
}

fn photo_at(frame: &Frame, list: &DisplayList, x: f64, y: f64) -> Option<OriginalRequestKey> {
    let (photo, _) = list.photos.iter().zip(&list.holes).rev().find(|(photo, hole)| {
        contains(hole.x, hole.y, hole.width, hole.height, x, y)
            && contains(photo.x, photo.y, photo.width, photo.height, x, y)
    })?;
    frame.slots[photo.slot].key.clone()
}

const SHADER: &str = r#"
struct VsOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs(@location(0) pos: vec2<f32>, @location(1) uv: vec2<f32>) -> VsOut {
    var out: VsOut;
    out.pos = vec4<f32>(pos, 0.0, 1.0);
    out.uv = uv;
    return out;
}

@group(0) @binding(0) var tex: texture_2d<f32>;
@group(0) @binding(1) var samp: sampler;

@fragment
fn fs(in: VsOut) -> @location(0) vec4<f32> {
    return textureSample(tex, samp, in.uv);
}
"#;


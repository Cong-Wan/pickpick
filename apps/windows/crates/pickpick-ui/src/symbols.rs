// version: 1.0
// author: wilbur
// decription: 按显示缩放比例绘制品牌标志与图库操作图标

use super::*;

impl Painter<'_> {
    pub(super) fn symbol(&mut self, icon: &IconCmd) {
        use IconKind::*;
        let (mut x, mut y, mut size, c) = (icon.x, icon.y, icon.size, icon.color);
        if matches!(icon.kind, Eye | List) && size > 35.0 {
            self.panel((x, y, size, size), 11.0, SELECTED, SELECTED, 0.0);
            x += 7.0;
            y += 7.0;
            size -= 14.0;
        }
        let s = size / 24.0;
        let width = (s * crate::theme::ICON_STROKE).clamp(1.1, 2.6);
        let clear = SURFACE.with_alpha(0);
        let path = |paint: &mut Self, points: &[(f64, f64)]| {
            for p in points.windows(2) {
                paint.stroke(x + p[0].0 * s, y + p[0].1 * s, x + p[1].0 * s, y + p[1].1 * s, width, c);
            }
        };
        let rect = |paint: &mut Self, left, top, w, h, r, fill| {
            paint.panel((x + left * s, y + top * s, w * s, h * s), r * s, fill, c, width);
        };
        let dot = |paint: &mut Self, a, b, r, fill| rect(paint, a - r, b - r, r * 2.0, r * 2.0, r, fill);
        match icon.kind {
            Prints => unreachable!(),
            Brand => {
                let scale = self.scale;
                let unit = size / 34.0;
                self.area((x, y, size, size), |px, py| {
                    let shape = |cx, cy, angle: f64, side, radius| {
                        let (sin, cos) = angle.to_radians().sin_cos();
                        let dx = (px - x) / unit - cx;
                        let dy = (py - y) / unit - cy;
                        distance((-side * 0.5, -side * 0.5, side, side), radius, dx * cos + dy * sin, dy * cos - dx * sin)
                    };
                    let rear = shape(12.591, 15.456, -10.2, 19.85, 3.1);
                    let front = shape(20.0, 19.0, 8.0, 22.0, 4.5);
                    if front < 0.8 { mix(c, SURFACE, (0.5 + (front + 0.8) * scale * unit).clamp(0.0, 1.0)) }
                    else { fade(c, 0.5 + (1.3 - rear.abs()) * scale * unit) }
                });
                self.stroke(x + 14.75 * unit, y + 18.25 * unit, x + 17.9 * unit, y + 22.55 * unit, unit * 2.6, SURFACE);
                self.stroke(x + 17.9 * unit, y + 22.55 * unit, x + 25.85 * unit, y + 16.1 * unit, unit * 2.6, SURFACE);
            }
            Key => self.panel((x, y, size, 20.0), 5.0, SURFACE.with_alpha(26), SURFACE.with_alpha(87), 1.0),
            Keyboard => {
                rect(self, 0.5, 5.0, 23.0, 14.0, 2.6, clear);
                for row in 0..2 {
                    for col in 0..6 {
                        let a = 4.5 + col as f64 * 3.0;
                        let b = 9.0 + row as f64 * 3.0;
                        self.stroke(x + a * s, y + b * s, x + a * s, y + b * s, 1.55 * s, c);
                    }
                }
                path(self, &[(7.0, 15.0), (17.0, 15.0)]);
            }
            Folder => {
                path(self, &[(2.0, 19.0), (2.0, 5.0), (3.0, 4.0), (9.0, 4.0), (11.0, 6.0), (21.0, 6.0), (22.0, 7.0), (22.0, 19.0), (21.0, 20.0), (3.0, 20.0), (2.0, 19.0)]);
                path(self, &[(2.0, 9.0), (22.0, 9.0)]);
            }
            Shield => {
                path(self, &[(12.0, 1.5), (20.0, 4.5), (20.0, 13.0), (18.5, 17.0), (16.0, 19.5), (12.0, 22.0), (8.0, 19.5), (5.5, 17.0), (4.0, 13.0), (4.0, 4.5), (12.0, 1.5)]);
                path(self, &[(8.0, 11.5), (11.0, 14.5), (16.5, 8.0)]);
            }
            Info => {
                dot(self, 12.0, 12.0, 11.0, clear);
                dot(self, 12.0, 7.0, 1.4, c);
                path(self, &[(10.5, 11.0), (12.0, 11.0), (12.0, 17.0)]);
                path(self, &[(10.0, 17.0), (14.0, 17.0)]);
            }
            Close => {
                path(self, &[(5.0, 5.0), (19.0, 19.0)]);
                path(self, &[(5.0, 19.0), (19.0, 5.0)]);
            }
            Back => path(self, &[(16.0, 3.0), (7.0, 12.0), (16.0, 21.0)]),
            Next => path(self, &[(8.0, 3.0), (17.0, 12.0), (8.0, 21.0)]),
            Check => path(self, &[(3.0, 12.5), (10.0, 19.5), (21.0, 3.5)]),
            Eye => {
                for sign in [-1.0, 1.0] {
                    let mut previous = (0.75, 12.0);
                    for i in 1..=16 {
                        let t = i as f64 / 16.0;
                        let point = (0.75 + t * 22.5, 12.0 + sign * 27.0 * t * (1.0 - t));
                        path(self, &[previous, point]);
                        previous = point;
                    }
                }
                dot(self, 12.0, 12.0, 4.0, c);
                self.panel((x + 11.0 * s, y + 9.5 * s, 2.7 * s, 2.7 * s), 1.35 * s, SURFACE, SURFACE, 0.0);
            }
            List => {
                dot(self, 5.4, 6.5, 4.0, c);
                dot(self, 5.4, 17.5, 4.0, clear);
                self.stroke(x + 3.7 * s, y + 6.6 * s, x + 5.0 * s, y + 8.1 * s, s, SURFACE);
                self.stroke(x + 5.0 * s, y + 8.1 * s, x + 7.1 * s, y + 4.8 * s, s, SURFACE);
                path(self, &[(12.5, 6.5), (22.0, 6.5)]);
                path(self, &[(12.5, 17.5), (22.0, 17.5)]);
            }
            Stack => {
                let fill = if c == SURFACE { clear } else { BACKGROUND };
                rect(self, 0.5, 0.5, 18.0, 18.0, 3.0, clear);
                rect(self, 5.5, 5.5, 18.0, 18.0, 3.0, fill);
            }
            Photo => {
                rect(self, 0.5, 2.5, 23.0, 19.0, 3.0, clear);
                dot(self, 7.0, 8.5, 2.2, c);
                let scale = self.scale;
                self.area((x + s, y + 10.0 * s, 22.0 * s, 10.0 * s), |px, py| {
                    let u = (px - x) / s;
                    let v = (py - y) / s;
                    let ridge = (13.5 + (u - 6.0).abs()).min(10.0 + (u - 15.0).abs());
                    fade(c, 0.5 + (v - ridge) * s * scale)
                });
            }
            Calendar => {
                rect(self, 1.0, 2.0, 22.0, 20.0, 3.0, clear);
                rect(self, 1.0, 2.0, 22.0, 5.0, 2.0, c);
                for row in 0..3 { for col in 0..4 { dot(self, 5.0 + col as f64 * 4.7, 10.0 + row as f64 * 4.0, 1.1, c); } }
            }
            Heart => {
                let mut previous = (12.0, 21.0);
                for i in 1..=40 {
                    let t = std::f64::consts::PI + std::f64::consts::TAU * i as f64 / 40.0;
                    let point = (12.0 + 10.5 * t.sin().powi(3), 10.5 - 0.62 * (13.0 * t.cos() - 5.0 * (2.0 * t).cos() - 2.0 * (3.0 * t).cos() - (4.0 * t).cos()));
                    path(self, &[previous, point]);
                    previous = point;
                }
            }
            Bin => {
                path(self, &[(5.0, 6.0), (6.0, 21.0), (7.0, 22.0), (17.0, 22.0), (18.0, 21.0), (19.0, 6.0)]);
                path(self, &[(2.0, 5.0), (22.0, 5.0)]);
                path(self, &[(9.0, 5.0), (9.0, 2.0), (15.0, 2.0), (15.0, 5.0)]);
                for a in [9.5, 14.5] { path(self, &[(a, 9.0), (a, 18.0)]); }
            }
        }
    }
}

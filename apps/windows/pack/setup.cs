// version: 1.0
// author: wilbur
// decription: 当前用户的中文安装向导和独立解压入口

using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Reflection;
using System.Security.Cryptography;
using System.Windows.Forms;

[assembly: AssemblyTitle("pickpick 安装向导")]
[assembly: AssemblyProduct("pickpick")]
[assembly: AssemblyVersion("@fileVersion@")]
[assembly: AssemblyFileVersion("@fileVersion@")]
[assembly: AssemblyInformationalVersion("@version@")]

internal static class package {
    public const string version = "@version@";
    public const string folder = "pickpick-" + version;
    public const string title = "安装 pickpick " + version;

    public static string destination(string parent) {
        if (!Directory.Exists(parent)) throw new DirectoryNotFoundException("请选择现有文件夹。");
        var target = Path.Combine(Path.GetFullPath(parent), folder);
        if (File.Exists(target) || Directory.Exists(target))
            throw new IOException("该位置已有同名文件或文件夹，请选择其他位置。原有内容将保留。");
        return target;
    }

    static Stream payload() {
        return Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip");
    }

    public static string pathLines(string path, int width, Font font) {
        var lines = new List<string>();
        var offset = 0;
        while (offset < path.Length) {
            var take = path.Length - offset;
            while (take > 1 && TextRenderer.MeasureText(path.Substring(offset, take), font).Width > width) {
                var cut = path.LastIndexOf('\\', offset + take - 1, take);
                if (cut <= offset) { cut = offset + take / 2; break; }
                take = cut - offset + 1;
            }
            lines.Add(path.Substring(offset, take));
            offset += take;
        }
        return string.Join("\n", lines.ToArray());
    }

    public static long size() {
        using (var stream = payload())
        using (var archive = new ZipArchive(stream, ZipArchiveMode.Read))
            return archive.Entries.Sum(entry => entry.Length);
    }

    public static string install(string parent, Action<int, string> report) {
        var target = destination(parent);
        var staging = Path.Combine(Path.GetDirectoryName(target), "pickpick-" + Guid.NewGuid().ToString("N"));
        using (var stream = payload())
        using (var archive = new ZipArchive(stream, ZipArchiveMode.Read))
        using (var reader = new StreamReader(archive.GetEntry("MANIFEST.sha256").Open()))
        using (var sha = SHA256.Create()) {
            var manifest = reader.ReadToEnd();
            var lines = manifest.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            if (lines.Length + 1 != archive.Entries.Count) throw new InvalidDataException("安装包清单不完整。");
            var total = archive.Entries.Sum(entry => entry.Length);
            var done = 0L;
            Directory.CreateDirectory(staging);
            foreach (var line in lines) {
                var name = line.Substring(66);
                var file = Path.GetFullPath(Path.Combine(staging, name));
                if (!file.StartsWith(staging + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidDataException("安装包路径无效。");
                var entry = archive.GetEntry(name);
                Directory.CreateDirectory(Path.GetDirectoryName(file));
                report((int)(done * 100 / total), "正在安装 " + name);
                entry.ExtractToFile(file);
                using (var bytes = File.OpenRead(file)) {
                    var digest = BitConverter.ToString(sha.ComputeHash(bytes)).Replace("-", "");
                    if (digest != line.Substring(0, 64)) throw new InvalidDataException("文件校验失败，请重新下载安装包。\n" + name);
                }
                done += entry.Length;
            }
            archive.GetEntry("MANIFEST.sha256").ExtractToFile(Path.Combine(staging, "MANIFEST.sha256"));
        }
        Directory.Move(staging, target);
        report(100, "安装文件已校验");
        return target;
    }

    public static void shortcut(string path, Environment.SpecialFolder location) {
        string destination = Path.Combine(Environment.GetFolderPath(location), "pickpick " + version + ".lnk");
        dynamic shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell", true));
        if (File.Exists(destination)) {
            string existing = null;
            try { existing = shell.CreateShortcut(destination).TargetPath as string; }
            catch (Exception) { existing = null; }
            if (string.IsNullOrEmpty(existing) ||
                !string.Equals(Path.GetFileName(existing), "pickpick.exe", StringComparison.OrdinalIgnoreCase))
                throw new IOException("已有同名快捷方式，已保留。");
        }
        dynamic link = shell.CreateShortcut(destination);
        link.TargetPath = Path.Combine(path, "pickpick.exe");
        link.WorkingDirectory = path;
        link.Save();
    }

    [STAThread]
    static int Main(string[] args) {
        try {
            if (args.Length == 2 && args[0] == "--extract") {
                install(args[1], delegate { });
                return 0;
            }
            if (args.Length != 0) return 2;
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new wizard());
            return 0;
        } catch (Exception error) {
            if (args.Length == 0) MessageBox.Show(error.Message, title, MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}

internal sealed class wizard : Form {
    readonly Color accent = Color.FromArgb(23, 105, 237);
    readonly Color secondary = Color.FromArgb(94, 105, 123);
    readonly Label heading, detail, status, step, hint;
    readonly TextBox parent;
    readonly Button back, next, cancel, open;
    readonly CheckBox desktop, menu, launch;
    readonly ProgressBar progress;
    readonly Panel options;
    readonly long bytes = package.size();
    string target;
    int page;

    T place<T>(Control owner, T control, int x, int y, int w, int h) where T : Control {
        control.SetBounds(x, y, w, h);
        owner.Controls.Add(control);
        return control;
    }

    Label label(Control owner, string text, int x, int y, int w, int h, float size, bool bold) {
        return place(owner, new Label { Text = text, AutoEllipsis = true, UseMnemonic = false,
            Font = new Font(Font.FontFamily, size, bold ? FontStyle.Bold : FontStyle.Regular),
            ForeColor = bold ? ForeColor : secondary, TextAlign = ContentAlignment.MiddleLeft }, x, y, w, h);
    }

    Button button(Control owner, string text, int x, int y, int width, EventHandler click) {
        var control = place(owner, new Button { Text = text, FlatStyle = FlatStyle.Flat, BackColor = Color.White,
            Cursor = Cursors.Hand, UseVisualStyleBackColor = false }, x, y, width, 36);
        control.FlatAppearance.BorderColor = Color.FromArgb(208, 215, 226);
        control.Click += click;
        return control;
    }

    public wizard() {
        SuspendLayout();
        AutoScaleDimensions = new SizeF(96, 96);
        AutoScaleMode = AutoScaleMode.Dpi;
        Text = package.title;
        Font = new Font("Microsoft YaHei UI", 10);
        Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size(620, 426);
        BackColor = Color.White;
        ForeColor = Color.FromArgb(27, 31, 39);
        place(this, new PictureBox { Image = Icon.ToBitmap(), SizeMode = PictureBoxSizeMode.Zoom }, 32, 21, 32, 32);
        label(this, "pickpick", 70, 15, 105, 40, 16, true);
        label(this, package.version + "   ·   Windows x64", 178, 19, 220, 36, 9, false);
        step = label(this, "", 412, 19, 174, 36, 10, false);
        step.TextAlign = ContentAlignment.MiddleRight;
        step.ForeColor = accent;
        place(this, new Panel { BackColor = Color.FromArgb(224, 227, 233) }, 0, 72, 620, 1);
        heading = label(this, "", 30, 90, 560, 41, 16, true);
        detail = label(this, "", 32, 136, 556, 50, 10, false);
        detail.AutoEllipsis = false;
        options = place(this, new Panel(), 32, 188, 556, 140);
        parent = place(options, new TextBox { AccessibleName = "安装位置", Text = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData) }, 2, 9, 453, 30);
        button(options, "浏览…", 466, 3, 88, choose);
        status = label(options, "", 0, 45, 554, 42, 9, false);
        desktop = place(options, new CheckBox { Text = "创建桌面快捷方式" }, 3, 96, 196, 32);
        menu = place(options, new CheckBox { Text = "添加到开始菜单", Checked = true }, 222, 96, 240, 32);
        parent.TextChanged += delegate { showPath(); };
        progress = place(this, new ProgressBar(), 34, 214, 552, 12);
        launch = place(this, new CheckBox { Text = "完成后启动 pickpick", Checked = true }, 35, 267, 255, 32);
        open = button(this, "打开安装目录", 34, 222, 145, delegate {
            try { Process.Start(new ProcessStartInfo(target) { UseShellExecute = true }); }
            catch (Exception error) { MessageBox.Show(this, error.Message, "无法打开安装目录"); }
        });
        hint = label(this, "启动后，将照片文件夹拖到首页，或按 Ctrl+O 选择文件夹。", 33, 301, 555, 28, 9, false);
        var footer = place(this, new Panel { BackColor = Color.FromArgb(245, 246, 248) }, 0, 354, 620, 72);
        cancel = button(footer, "取消", 32, 18, 84, delegate { Close(); });
        back = button(footer, "上一步", 368, 18, 94, delegate { showPage(0); });
        next = button(footer, "下一步", 474, 18, 114, advance);
        next.BackColor = accent;
        next.FlatAppearance.BorderSize = 0;
        next.FlatAppearance.MouseOverBackColor = Color.FromArgb(16, 95, 217);
        next.ForeColor = Color.White;
        AcceptButton = next;
        CancelButton = cancel;
        FormClosing += delegate(object sender, FormClosingEventArgs e) { e.Cancel = page == 2; };
        showPage(0);
        ResumeLayout(true);
    }

    void showPath() {
        status.ForeColor = secondary;
        status.Text = "将新建 " + parent.Text.Trim().TrimEnd('\\', '/') + "\\" + package.folder;
    }

    void choose(object sender, EventArgs e) {
        using (var picker = new FolderBrowserDialog { Description = "选择安装位置，将在其中新建 " + package.folder, SelectedPath = parent.Text }) {
            if (picker.ShowDialog(this) == DialogResult.OK) parent.Text = picker.SelectedPath;
        }
    }

    void showPage(int value) {
        page = value;
        step.Text = new[] { "1 / 3    欢迎", "2 / 3    安装选项", "3 / 3    正在安装", "3 / 3    安装完成" }[page];
        heading.Text = new[] { "欢迎使用 pickpick", "选择安装位置", "正在安装并校验文件", "pickpick 已安装" }[page];
        if (page == 3) {
            detail.Font = new Font(Font.FontFamily, 9.5f);
            var wrapped = package.pathLines(target, detail.Width, detail.Font);
            detail.Text = "安装位置\n" + wrapped;
            detail.Height = 24 + (wrapped.Split('\n').Length + 1) * 19;
            open.Top = detail.Bottom + 8;
            launch.Top = open.Bottom + 12;
            hint.Top = launch.Bottom + 6;
        } else {
            detail.Font = Font;
            detail.Text = new[] {
                "在电脑上预览照片、按拍摄日期挑选，或并排比较相似照片。\n\n安装仅为当前用户添加应用和所选快捷方式。\n已有照片、保护目录和恢复记录都会保留。\n\n下一步可以选择安装位置和快捷方式。",
                string.Format("请选择有写入权限的文件夹，约需 {0} MB 空间。\n安装向导会创建独立的版本目录，保留已有版本。", (bytes + 1048575) / 1048576),
                "正在准备安装文件…"
            }[page];
            detail.Height = (int)(heading.Height * (page == 0 ? 4.7 : 1.23));
        }
        options.Visible = back.Visible = page == 1;
        if (page == 1) showPath();
        cancel.Visible = page < 2;
        next.Visible = page != 2;
        progress.Visible = page == 2;
        open.Visible = launch.Visible = hint.Visible = page == 3;
        next.Text = new[] { "下一步", "安装", "安装中", "完成" }[page];
        if (page == 3) CancelButton = null;
        if (next.Visible) next.Focus();
    }

    void advance(object sender, EventArgs e) {
        if (page == 0) { showPage(1); return; }
        if (page == 3) {
            if (launch.Checked) {
                try { Process.Start(new ProcessStartInfo(Path.Combine(target, "pickpick.exe")) { WorkingDirectory = target, UseShellExecute = false }); }
                catch (Exception error) { MessageBox.Show(this, error.Message, "无法启动 pickpick"); return; }
            }
            Close();
            return;
        }
        if (page != 1) return;
        string location = parent.Text.Trim();
        try {
            var path = package.destination(location);
            if (!path.StartsWith(@"\\")) {
                var drive = new DriveInfo(Path.GetPathRoot(path));
                if (drive.AvailableFreeSpace < bytes) throw new IOException("可用空间不足，请选择其他磁盘。");
            }
        } catch (Exception error) { problem(error); return; }
        progress.Value = 0;
        showPage(2);
        var worker = new BackgroundWorker { WorkerReportsProgress = true };
        worker.DoWork += delegate(object source, DoWorkEventArgs args) { args.Result = package.install(location, worker.ReportProgress); };
        worker.ProgressChanged += delegate(object source, ProgressChangedEventArgs args) {
            progress.Value = args.ProgressPercentage;
            detail.Text = args.UserState.ToString();
        };
        worker.RunWorkerCompleted += delegate(object source, RunWorkerCompletedEventArgs args) {
            worker.Dispose();
            if (args.Error != null) { problem(args.Error); return; }
            target = (string)args.Result;
            showPage(3);
            if (desktop.Checked) addShortcut(Environment.SpecialFolder.DesktopDirectory);
            if (menu.Checked) addShortcut(Environment.SpecialFolder.Programs);
        };
        worker.RunWorkerAsync();
    }

    void addShortcut(Environment.SpecialFolder location) {
        try { package.shortcut(target, location); }
        catch (Exception error) { MessageBox.Show(this, "应用已安装，快捷方式创建失败。\n" + error.Message, package.title, MessageBoxButtons.OK, MessageBoxIcon.Warning); }
    }

    void problem(Exception error) {
        showPage(1);
        status.ForeColor = Color.Firebrick;
        status.Text = error.Message;
        parent.Focus();
    }
}

// version: 1.1
// author: wilbur
// decription: pickpick Windows 可执行入口

fn main() {
    if let Err(message) = pickpick_ui::run_with_version(env!("PICKPICK_DISPLAY_VERSION")) {
        eprintln!("{message}");
        std::process::exit(1);
    }
}

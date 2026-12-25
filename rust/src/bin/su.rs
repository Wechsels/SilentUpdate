#![windows_subsystem = "windows"]

use silentupdate::{cli, gui, win};

fn main() {
    #[cfg(windows)]
    unsafe {
        use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    let args: Vec<String> = std::env::args().skip(1).collect();

    // Panic safety net: log to file so background runs never silently vanish
    std::panic::set_hook(Box::new(|info| {
        silentupdate::model::log("ERROR", "panic", &format!("{info}"));
    }));

    if let Some(code) = cli::dispatch(&args) {
        // Give console flush a moment when attached
        std::thread::sleep(std::time::Duration::from_millis(80));
        std::process::exit(code);
    }

    // Launch tray. Single instance per session.
    let mutex = win::GlobalMutex::try_acquire(r"Local\SilentUpdate.Tray.v3");
    if mutex.is_none() {
        win::signal_event(win::SHOW_EVENT_NAME);
        return;
    }

    let show_now = args.iter().any(|a| a == "--show");
    let code = gui::run_tray(show_now);
    drop(mutex);
    std::process::exit(code);
}

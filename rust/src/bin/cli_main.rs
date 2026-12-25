// Console-subsystem CLI entry point (`silentupdate-cli.exe`).
// Behaves identically to `SilentUpdate.exe <cli-command>`, but attaches synchronously
// to the parent terminal so `silentupdate` in cmd/pwsh blocks until completion with proper exit code.

use silentupdate::{cli, model};

fn main() {
    std::panic::set_hook(Box::new(|info| {
        model::log("ERROR", "panic", &format!("{info}"));
    }));

    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(code) = cli::dispatch(&args) {
        std::process::exit(code);
    }

    // No CLI subcommand matched: forward to GUI tray for --show / bare invocation
    let exe = model::paths().root.join("SilentUpdate.exe");
    let target = if exe.exists() {
        exe
    } else {
        std::env::current_exe().unwrap_or(exe)
    };
    // Do NOT block if launching tray GUI
    #[cfg(windows)]
    {
        use std::process::{Command, Stdio};
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(&target);
        cmd.args(&args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
        cmd.creation_flags(0x08000000); // CREATE_NO_WINDOW
        let _ = cmd.spawn();
    }
    std::process::exit(0);
}

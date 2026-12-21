# SilentUpdate desktop

The overview answers two questions: what is the monitor waiting for, and what would it change? Keep the current phase and explanation together. Preview is the primary action. Manual maintenance requires confirmation. A preview can stage an exclusion; it takes effect when the user saves settings.

## Window

- Use the native Windows frame, system shortcuts and accessible controls. The reference client size is 1080 × 704 logical pixels, with a 912 × 560 minimum. The rail stays 192 units wide. Long settings pages scroll above the fixed save row.
- Keep the overview, queue and history above the sidebar divider. Group schedule, safety and package rules below. The About page owns file locations, project links and removal.
- The schedule page's first group (启动与托盘) includes the new **以管理员权限运行更新** switch after launch-at-sign-in and hide-tray. It is off by default, explains that saving requests Windows authorization, and only commits after the elevated helper verifies the highest-privilege task. Turning it off asks for authorization again.
- Use Microsoft YaHei UI at 14 logical pixels for body text, 24 for page headings and 28 for the current phase. Use Consolas for logs. `Ctrl+Tab` moves between pages, `F5` refreshes the current view and `Ctrl+S` saves settings.

## Color and motion

| Role | Color |
| --- | --- |
| Text / supporting text | `#18243D` / `#556782` |
| Navigation / divider | `#F4F7FC` / `#E1E7F1` |
| Action / selection | `#2553D4` / `#E1EAFF` |
| Success / warning / error | `#077D60` / `#9E5B0C` / `#B6353E` |

Always pair a result color with text. Keep the landscape still. Show progress only during a command. Timer refreshes should preserve the user's selection and any unsaved edits.

## Artwork and review

The orbital download mark in `docs/images/mark.png` and the Windows ICO sizes come from `Brand.Draw`. `NightSky.cs` draws the moon, lake and ridgelines, and `Theme.cs` draws the 24-unit navigation glyphs. No external image downloads are required.

The four numbered PNGs in `docs/images` — `01-overview.png`, `03-history.png`, `04-schedule.png` and `06-policy.png` — come from `SelfTest.RunUiSmoke` using sample data. They capture the window's client area at the current system DPI scale (recorded as `scale` in `ui-smoke.json`; the 2.1.0 captures used 1.25), and the schedule image includes the admin-mode row. Run `tests/Run-Release-Tests.ps1 -SkipLiveBackend -CheckWindowPaint` on an interactive desktop after layout changes, then copy the matching files from the newest `tests/artifacts/release-*/ui-shots` folder. Review the ten generated views, including the narrow schedule, the wide overview and the long-path About page. Keep machine-specific paths out of published screenshots.

WinForms `ButtonBase` defaults to `ControlStyles.Opaque`. Clear that flag for rounded buttons and switches so that each paint restores the parent background. An offscreen image alone can miss stale pixels from a reused buffer.

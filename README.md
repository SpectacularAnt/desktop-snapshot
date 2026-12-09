# Desktop Snapshot

A tiny macOS app that takes a "snapshot" of your desktop setup — which apps are open, which desktop (Space) each one is on, and where each window sits and how big it is — and brings it all back with one click.

Handy when you have to quit everything (for a test, a presentation, a restart) and want your workspace back afterwards.

## Using it

Click **Desktop Snapshot**. One small window appears:

- **Restore** (default — just press Return) brings back the selected layout: it steps through your desktops, opens any app that isn't running on the desktop it belongs to, and moves every window back into place.
- **Save Current Layout…** saves what's on screen now under a name. Save as many layouts as you like ("School", "Gaming", …) and pick one from the menu.
- Hold **Esc** during a restore to stop it.

The first time, macOS asks for permission: **System Settings → Privacy & Security → Accessibility → turn on Desktop Snapshot**. It needs this to switch desktops and move windows.

It also works from the command line (handy for Shortcuts or a keyboard shortcut):

```bash
open -a "Desktop Snapshot" --args restore "School"
```

```bash
open -a "Desktop Snapshot" --args save "School"
```

## Install

Requires macOS 13 or later and Apple's command-line tools (`xcode-select --install`).

```bash
git clone https://github.com/SpectacularAnt/desktop-snapshot.git
```

```bash
cd desktop-snapshot && ./build.sh
```

This builds the app into `~/Applications/Desktop Snapshot.app`. Drag it into your Dock.

Saved layouts live in `~/Library/Application Support/Desktop Snapshot/` as plain JSON.

## Limits

macOS doesn't offer a public way to manage desktops, so a few things aren't possible:

- **It won't create desktops.** Desktops stay around when you quit apps, so this rarely matters. If a layout needs more desktops than you have, Restore says so; add them in Mission Control (Ctrl+↑, then +).
- **One desktop per app.** macOS opens all of an app's new windows on the current desktop, so an app whose windows were spread over several desktops comes back on the one that had most of them.
- **Apps that are already open aren't moved between desktops** — their windows are only repositioned on the desktop they're on.
- **Browser tabs** aren't saved; turn on your browser's "continue where you left off" setting.
- Built and tested with **one display**.
- Switching desktops uses the default **Ctrl+← / Ctrl+→** shortcuts, so keep those enabled.

## How it works

- Windows and their desktops are read with `CGWindowListCopyWindowInfo` plus the long-standing private `CGSCopySpacesForWindows` / `CGSCopyManagedDisplaySpaces` calls that most Mac window managers use.
- While saving, it briefly visits each desktop to skip hidden helper windows that apps keep around.
- Restoring switches desktops with synthesized Ctrl+arrow presses, launches apps while the right desktop is showing, and sets window position/size through the Accessibility API.

## License

MIT — see [LICENSE](LICENSE).

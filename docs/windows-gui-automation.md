# Driving a Windows GUI from Linux over SSH

SSH lands in session 0 (network logon), so a GUI app started there is invisible.
Run the work inside the logged-on user's console session via an Interactive
scheduled task, and read results/screenshots back from files.

This applies to **ADMIN tier** only — the confined MONITOR/ACT wrappers expose
no arbitrary command execution.

## 1. Confirm the console session and task path

```powershell
ssh <windows-host> 'whoami && query user'
# USERNAME  SESSIONNAME  ID  STATE
# <console-user>  console  1   Active
```

An elevated account can create and run a task as the console user without a
password:

```powershell
schtasks /Create /TN app-probe `
  /TR "powershell -NoProfile -ExecutionPolicy Bypass -File C:\Users\Public\app-test\probe.ps1" `
  /SC ONCE /ST 23:59 /RU <console-user> /IT /F
schtasks /Run /TN app-probe
```

Have the probe write `whoami`, `(Get-Process -Id $PID).SessionId`, and
`[Environment]::UserInteractive` to a text file; read it after ~3 s. A result of
`session=1 interactive=True` confirms the path before spending time on UI code.

## 2. PowerShell harness (one task run = one full UI flow)

```powershell
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Mouse {
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
    public static void Click(int x, int y) {
        SetCursorPos(x, y);
        System.Threading.Thread.Sleep(200);
        mouse_event(2, 0, 0, 0, UIntPtr.Zero);
        mouse_event(4, 0, 0, 0, UIntPtr.Zero);
    }
}
"@

function Shot([string]$Path) {
    $b = [System.Windows.Forms.SystemInformation]::VirtualScreen
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
}

$proc = Get-Process <app> -ErrorAction Stop | Select-Object -First 1
[Microsoft.VisualBasic.Interaction]::AppActivate($proc.Id)   # required: SendKeys goes to the foreground window
Start-Sleep -Milliseconds 700
[System.Windows.Forms.SendKeys]::SendWait('%{F7}')            # example: open Settings
Start-Sleep -Seconds 2
Shot 'C:\Users\Public\app-test\settings.png'

[Mouse]::Click(<control-x>, <control-y>)
Start-Sleep -Milliseconds 1000
[Mouse]::Click(<item-x>, <item-y>)
Start-Sleep -Milliseconds 1000
Shot 'C:\Users\Public\app-test\settings-changed.png'

[Mouse]::Click(<ok-x>, <ok-y>)
Start-Sleep -Seconds 2
Shot 'C:\Users\Public\app-test\after.png'
'phase done' | Out-File -Encoding ascii C:\Users\Public\app-test\phase.txt
```

Upload scripts with `scp -O` (legacy SCP); the default SFTP-backed `scp` to
Windows OpenSSH can fail with `Connection closed`. Pull PNGs back the same way.

## 2a. Confirm the real window before sending keys

- Enumerate visible top-level windows from inside the console session
  (`EnumWindows` + `GetWindowText` + `GetWindowRect`). Do not trust the
  screenshot alone: an app canvas can contain a picture of a dialog, and
  `Get-Process` queried over SSH can report an empty `MainWindowTitle` for a
  window living in another session.
- A stray click can open a modal picker. While it is open, hotkeys to the main
  window do nothing — the modal is foreground and `AppActivate(<main pid>)` may
  appear to succeed. Find the blocker in the window list, activate it by exact
  title, send `{ESC}`, confirm it is gone, then continue.
- When vision times out repeatedly, get the dialog rectangle from
  `GetWindowRect` in a task script and crop that rectangle from the
  full-resolution screenshot. The rect is exact.

## 3. Coordinates: measure, don't guess

- Full screen is often 2560x1295. Vision on a 1280-wide downscale gives only
  approximate coordinates; a 1 px miss can land outside a popup.
- Crop the dialog at full resolution (`ffmpeg -i shot.png -vf 'crop=W:H:X:Y'`),
  ask vision for positions relative to the crop, then add the crop origin.
- For a Qt combo popup, locate the highlighted row by pixel colour: decode RGB
  (`ffmpeg -f rawvideo -pix_fmt rgb24`) and find rows where blue dominates. In
  a dark Fusion theme the selected row is a solid blue band; rows are ~20–21 px
  tall. Popups may open upward when the control sits low — pick the row relative
  to the highlighted one, not relative to the control.
- Keep open-dropdown, pick-item and OK in the **same** script. A PowerShell task
  finishing changes focus and closes the popup; a second task's click lands on
  the widget behind it (often OK), closing the dialog with the old value.
- Re-measure dialog coordinates every launch: apps restore saved window position,
  so a modal centres on a different parent origin than last run.
- Check the process exists after `Start-Process`. `Get-Process x | Select-Object
  -First 1` on no process yields `$null`; `AppActivate($null.Id)` then reports
  `Process '0' was not found`, which looks like a GUI problem but is a bad
  path/`WorkingDirectory`. Write the launch error to a file and fail before UI
  steps.
- After the click, screenshot the dialog **before** clicking OK and verify the
  value changed. Only then click OK and screenshot the main window; check
  icon/background pixels, not just that the dialog closed.

## 4. Read back and clean up

- Persistence check: a small task script reads the app's registry/config from
  the console user's hive (e.g. `HKCU\Software\<vendor>\<app>\...`) and writes
  values to a text file; `type` it over SSH.
- Delete scheduled tasks (`schtasks /Delete /TN <name> /F`), stop the app from
  inside a task or via `Get-Process <app> | Stop-Process -Force`, and remove
  scripts/screenshots unless leaving the result for the user.
- Restore or back up the console user's app config/registry before seeding a
  test state.

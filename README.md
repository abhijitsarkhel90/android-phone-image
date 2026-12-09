# PhoneImage: Android backup and restore for Windows (no root)

A small Windows app that copies an Android phone to your PC and restores it to another Android phone over USB, using Google's ADB tool.

## Files
- `Start-PhoneImage.bat`: double-click this to start the app.
- `PhoneImage.ps1`: the app (PowerShell + Windows Forms, nothing to compile).

## One-time setup
1. **Install ADB on the PC**: run `winget install Google.PlatformTools` in PowerShell, or download
   "SDK Platform-Tools for Windows" from https://developer.android.com/tools/releases/platform-tools
   and unzip it next to this file so that `platform-tools\adb.exe` exists.
2. **Turn on USB debugging** on each phone (exact steps are in the app's Help tab), connect by USB,
   unlock the phone and tap **Allow**.

## Moving from the old phone to the new one
1. **Backup tab**: select the old phone, tick apps and folders or files, choose a save folder, then click **Start BACKUP**.
2. Set up the new phone with Google's **Copy apps & data**, which brings logins and app data.
   Back up WhatsApp and export Authenticator codes first.
3. **Restore tab**: select the new phone, load the backup folder, tick what you want, then click **Start RESTORE**.
   - Apps already on the new phone are unticked.
   - Files that already exist and are identical are skipped.
   - If a file has the same name but different content, both are kept, and the backup copy is saved as `name_<suffix>.ext`.
   - Restart the phone afterwards so the Gallery picks up the restored photos.

Cancelled? Run it again to the same folder or phone. Anything already copied is skipped.

## Limits (Android rules, not this app)
Without root, Android does not let any PC tool copy **private app data**: logins, in-app chats, game saves,
`Android/data` and `Android/obb`. It also doesn't copy Wi-Fi passwords or SMS, contacts and call log.
Apps are restored fresh, so you log in again. Use Google's transfer and each app's own backup for those.

Logs: `backup.log` and `restore_*.log` in the backup folder.

## License
MIT - see [LICENSE](LICENSE).

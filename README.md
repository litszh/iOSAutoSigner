# iOSAutoSigner

Keep your own iOS apps alive on a free Apple ID — no $99/year developer
program. Free provisioning profiles expire after 7 days; this helper runs on
an always-on Mac and re-signs + reinstalls your apps before they expire.

## How it works

Every 30 minutes (LaunchAgent) it checks each app in `apps.json`. When the
last successful install is 5+ days old it:

1. Checks the target iPhone is paired/reachable (`devicectl`).
2. Checks the Xcode Apple ID account is still signed in; if Xcode lost it,
   recovers it via GUI automation (password from a dedicated keychain item,
   2FA code from System Settings on the trusted Mac).
3. Archives stale downloaded provisioning profiles so Xcode mints a fresh
   one instead of silently reusing the old profile.
4. Builds in a GUI Terminal window (a launchd-spawned xcodebuild cannot see
   the Xcode account) and installs with `devicectl`.
5. Verifies the new profile really expires ~7 days out — install success
   alone is not trusted.

## Requirements

- macOS with Xcode, signed in with your (free) Apple ID
- iPhone paired with the Mac; free Personal Team limits apply
  (3 devices, 3 apps per device, 10 App IDs)
- Peekaboo (brew install steipete/tap/peekaboo) for GUI automation during account recovery

## Setup

1. Run scripts/install.sh; it creates apps.json under
   ~/Library/Application Support/iOSAutoSigner/ from the example.
   Fill in your apps, device ID (xcrun devicectl list devices), team ID.
2. Export IOSAUTOSIGNER_APPLE_ID with your Apple ID.
3. `scripts/setup.sh` stores the Apple ID password in a dedicated keychain
   item (never in a file).
4. `make` builds and signs the helper with a stable identity so TCC and
   keychain trust survive rebuilds.
5. `scripts/install.sh` installs the LaunchAgents.

## Commands

- `ios-autosigner status` — account, devices, per-app profile expiry
- `ios-autosigner check` — exit 0 if the Xcode account is present
- `ios-autosigner refresh-now` — force a refresh cycle
- `ios-autosigner build-only` — build without installing

Logs: `~/Library/Logs/ios-autosigner.log`. Passwords and 2FA codes are
never logged.

## License

MIT

---

## 中文说明

让自己写的 iOS app 在免费 Apple ID 下一直活着，不用交 $99/年的开发者账号。免费签名每 7 天过期，过期 app 就打不开；这个工具跑在家里常开的 Mac 上，到期前自动重新签名安装。

每 30 分钟检查一次，离过期还有 2 天时：确认手机在家且已配对；Xcode 把账号弄丢了就自动登回来（密码只存钥匙串，2FA 码从受信任的 Mac 上取）；清掉旧签名文件防止 Xcode 复用；在 GUI 里构建并装回手机；最后验证新签名真的延了 7 天，不看表面成功。

需要：一台常开的 Mac + Xcode、免费 Apple ID（最多 3 台设备、每台 3 个 app）、Peekaboo（`brew install steipete/tap/peekaboo`，只用于账号恢复的 GUI 自动化，不用 AI）。

安装：复制 `apps.example.json` 填自己的 app 和设备 ID，设 `IOSAUTOSIGNER_APPLE_ID`，跑 `scripts/setup.sh` 存密码，`scripts/install.sh` 装 LaunchAgent。

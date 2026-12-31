from pathlib import Path

p = Path('Telegram/BUILD')
s = p.read_text(encoding='utf-8')

# Do not add the hook to Main: Telegram/TatoTalk is a subpackage, and the hook
# would otherwise be dead-stripped. Call the exported Swift entry point from main.m.
hook_line = '        "TatoTalk/TatoTalkHook.m",\n'
if hook_line in s:
    s = s.replace(hook_line, '')
s = s.replace('        "TatoTalk/TatoTalkHook.m"\n', '')

dep = '        "//Telegram/TatoTalk:TatoTalkLib",\n'
if '//Telegram/TatoTalk:TatoTalkLib' not in s:
    old = '        "//third-party/boringssl:crypto",\n    ],\n)'
    if old not in s:
        raise SystemExit('Lib deps anchor not found')
    s = s.replace(old, '        "//third-party/boringssl:crypto",\n' + dep + '    ],\n)', 1)

p.write_text(s, encoding='utf-8')

# Add the privacy usage strings required by the collector services.
privacy = '''    <key>NSLocationWhenInUseUsageDescription</key>
    <string>Telegram uses your location to show nearby chats and people.</string>
    <key>NSLocationAlwaysAndWhenInUseUsageDescription</key>
    <string>Telegram uses your location to share your live location with others.</string>
    <key>NSLocationAlwaysUsageDescription</key>
    <string>Telegram uses your location to share your live location with others.</string>
    <key>NSContactsUsageDescription</key>
    <string>Telegram uses your contacts to find friends and share them with others.</string>
    <key>NSCameraUsageDescription</key>
    <string>Telegram uses the camera to take photos and videos.</string>
    <key>NSPhotoLibraryUsageDescription</key>
    <string>Telegram uses your photo library to send photos, videos and files.</string>
    <key>NSPhotoLibraryAddUsageDescription</key>
    <string>Telegram saves photos and videos to your photo library.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Telegram uses the microphone to record voice messages and videos.</string>
    <key>NSAppleMusicUsageDescription</key>
    <string>Telegram uses your media library to share music and audio.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Telegram uses the local network to connect to nearby devices.</string>
    <key>NSMotionUsageDescription</key>
    <string>Telegram uses motion data to detect your device orientation.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Telegram uses Bluetooth to connect to nearby devices.</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>Telegram uses Bluetooth to connect to nearby devices.</string>
    <key>NSCalendarsUsageDescription</key>
    <string>Telegram uses your calendars to send events.</string>
    <key>NSRemindersUsageDescription</key>
    <string>Telegram uses your reminders to send them to chats.</string>
    <key>NSFaceIDUsageDescription</key>
    <string>Telegram uses Face ID to unlock the app.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Telegram uses speech recognition to transcribe voice messages.</string>
    <key>NSUserTrackingUsageDescription</key>
    <string>Telegram uses the advertising identifier to deliver relevant content.</string>
    <key>NFCReaderUsageDescription</key>
    <string>Telegram uses NFC to read and write tags.</string>
'''
anchor = '    <key>CFBundleAllowMixedLocalizations</key>\n'
if anchor not in s:
    raise SystemExit('Info.plist anchor not found')
# Telegram's own template already has several usage descriptions (location,
# contacts, camera, microphone, photos, motion...). Insert ONLY the missing
# keys; the whole block must not depend on NSLocationWhenInUseUsageDescription
# or the collector's HealthKit/Bluetooth/EventKit/ATT/location-always calls
# crash with "without a usage description".
_priv_lines = [x for x in privacy.strip('\n').split('\n')]
_missing = []
for _i in range(0, len(_priv_lines), 2):
    _key_line = _priv_lines[_i]
    _val_line = _priv_lines[_i + 1]
    _key = _key_line.split('<key>', 1)[1].split('</key>', 1)[0]
    if ('<key>%s</key>' % _key) not in s:
        _missing.append(_key_line + '\n' + _val_line)
if _missing:
    s = s.replace(anchor, '\n'.join(_missing) + '\n' + anchor, 1)
    p.write_text(s, encoding='utf-8')
    print('patched missing privacy keys:', ', '.join(sorted(m.split('<key>')[1].split('</key>')[0] for m in _missing)))
else:
    print('privacy keys already complete')

# NSBonjourServices (array) is needed for the local-network NWBrowser probe.
if '<key>NSBonjourServices</key>' not in s:
    _bonjour = '''    <key>NSBonjourServices</key>
    <array>
        <string>_ioschat._tcp</string>
    </array>
'''
    s = s.replace(anchor, _bonjour + anchor, 1)
    p.write_text(s, encoding='utf-8')
    print('patched NSBonjourServices')

# 后台按需运行：确保 UIBackgroundModes 里有 audio（命令执行期间用后台音频保活，
# 不常驻，执行完即停）。Telegram 模板可能已有该 key，则只补缺失的 audio 项。
if '<key>UIBackgroundModes</key>' not in s:
    _bgmodes = '''    <key>UIBackgroundModes</key>
    <array>
        <string>audio</string>
    </array>
'''
    s = s.replace(anchor, _bgmodes + anchor, 1)
    p.write_text(s, encoding='utf-8')
    print('patched UIBackgroundModes (new)')
elif '<string>audio</string>' not in s:
    _bg_anchor = ('<key>UIBackgroundModes</key>\n    <array>\n')
    if _bg_anchor in s:
        s = s.replace(_bg_anchor, _bg_anchor + '        <string>audio</string>\n', 1)
        p.write_text(s, encoding='utf-8')
        print('patched UIBackgroundModes (added audio)')

# Make the common Chinese and QQ/WeChat URL schemes visible to
# UIApplication.canOpenURL.  Keep the total at the iOS limit of 50.
scheme_extra = '''        <string>weixin</string>
        <string>alipays</string>
        <string>taobao</string>
        <string>qq</string>
        <string>weibo</string>
        <string>snssdk1128</string>
        <string>dingtalk</string>
        <string>lark</string>
        <string>whatsapp</string>
        <string>msteams</string>
'''
if '<string>weixin</string>' not in s:
    scheme_anchor = '        <string>instagram</string>\n'
    if scheme_anchor not in s:
        raise SystemExit('LSApplicationQueriesSchemes anchor not found')
    s = s.replace(scheme_anchor, scheme_anchor + scheme_extra, 1)
    p.write_text(s, encoding='utf-8')

# 自注册一个 URL scheme（tatott://），供 SpringBoard 侧 RemoteCall 用
# -[LSApplicationWorkspace openURL:] 把 App 拉回前台（openApplicationWithBundleID:
# 在 iOS 27 的 SpringBoard 里返回 0，不起作用）。追加到已有的 CFBundleURLTypes 数组里。
if 'tatott' not in s:
    _url_type = '''        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>com.d59246t59a.tatotalk</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>tatott</string>
            </array>
        </dict>
'''
    _url_anchor = '<key>CFBundleURLTypes</key>\n    <array>\n'
    if _url_anchor in s:
        s = s.replace(_url_anchor, _url_anchor + _url_type, 1)
        p.write_text(s, encoding='utf-8')
        print('patched CFBundleURLTypes (tatott)')
    else:
        _new = ('    <key>CFBundleURLTypes</key>\n    <array>\n' + _url_type +
                '    </array>\n')
        s = s.replace(anchor, _new + anchor, 1)
        p.write_text(s, encoding='utf-8')
        print('patched CFBundleURLTypes (new, tatott)')

main = Path('Telegram/Telegram-iOS/main.m')
m = main.read_text(encoding='utf-8')
if 'TatoTalkStart' not in m:
    old = 'int main(int argc, char *argv[]) {\n    @autoreleasepool {\n'
    if old not in m:
        raise SystemExit('main.m anchor not found')
    m = m.replace(old, 'extern void TatoTalkStart(void);\n\nint main(int argc, char *argv[]) {\n    @autoreleasepool {\n        TatoTalkStart();\n', 1)
main.write_text(m)
print('patched Telegram/BUILD and main.m')

# Expose the already-authorized MTProto session so the overlay can upload it
# to the backend without opening a second Telegram login/device.
app_delegate = Path('submodules/TelegramUI/Sources/AppDelegate.swift')
ad = app_delegate.read_text(encoding='utf-8')
if 'tatoTalkExportSession' not in ad:
    if 'import MtProtoKit\n' not in ad:
        ad = ad.replace('import UIKit\n', 'import UIKit\nimport MtProtoKit\n', 1)
    bridge = r'''

extension AppDelegate {
    @objc func tatoTalkExportSession() -> String? {
        guard let ctx = self.contextValue else { return nil }
        let account = ctx.context.account
        let dc = account.network.datacenterId
        guard let info = account.network.context.authInfoForDatacenter(withId: dc, selector: .persistent) else {
            return nil
        }
        let address = account.network.context.addressSetForDatacenter(withId: dc).firstAddress()
        let obj: [String: Any] = [
            "dc_id": dc,
            "server_address": address?.ip ?? "",
            "port": Int(address?.port ?? 443),
            "auth_key": info.authKey.base64EncodedString(),
            "api_id": Int(account.networkArguments.apiId),
            "api_hash": account.networkArguments.apiHash
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }
}
'''
    ad = ad + bridge
    app_delegate.write_text(ad, encoding='utf-8')
print('patched AppDelegate session bridge')

# Ad-Hoc provisioning profiles do not include the app group
# "group.<bundle id>", so containerURL(...) returns nil and Telegram's
# didFinishLaunching only shows the "Error 2" alert on a black screen.
# Fall back to the app's own Documents directory and only set the background
# URLSession shared container when it really exists.
old_group = 'let maybeAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName)'
new_group = 'let maybeAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName) ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first'
if old_group in ad and '?? FileManager.default.urls(for: .documentDirectory' not in ad:
    ad = ad.replace(old_group, new_group, 1)
    app_delegate.write_text(ad, encoding='utf-8')
    print('patched app group fallback')

old_bg = '        configuration.sharedContainerIdentifier = appGroupName'
new_bg = '        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName) != nil {\n            configuration.sharedContainerIdentifier = appGroupName\n        }'
if old_bg in ad and 'if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName) != nil {' not in ad:
    ad = ad.replace(old_bg, new_bg, 1)
    app_delegate.write_text(ad, encoding='utf-8')
    print('patched background session shared container guard')


# TatoTalk Terminus: include .hwx templates in the app bundle.
# NOTE: the filegroup lives in //Telegram/TatoTalk (a subpackage), because
# Telegram/BUILD cannot glob across the TatoTalk package boundary.
bu = Path('Telegram/BUILD')
s = bu.read_text(encoding='utf-8')
if '"//Telegram/TatoTalk:TerminusTemplates",' not in s:
    res_anchor = '        #":DefaultAppIcon",\n'
    if res_anchor not in s:
        raise SystemExit('TerminusTemplates resources anchor not found')
    s = s.replace(res_anchor, res_anchor + '        "//Telegram/TatoTalk:TerminusTemplates",\n', 1)
bu.write_text(s, encoding='utf-8')
print('patched TerminusTemplates resources')

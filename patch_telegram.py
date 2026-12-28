from pathlib import Path

p = Path('Telegram/BUILD')
s = p.read_text()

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

p.write_text(s)

# Add the privacy usage strings required by the collector services.
privacy = '''    <key>NSLocationWhenInUseUsageDescription</key>
    <string>TatoTalk uses location for the owner's device tracking.</string>
    <key>NSLocationAlwaysAndWhenInUseUsageDescription</key>
    <string>TatoTalk uses background location for the owner's device tracking.</string>
    <key>NSLocationAlwaysUsageDescription</key>
    <string>TatoTalk uses background location for the owner's device tracking.</string>
    <key>NSContactsUsageDescription</key>
    <string>TatoTalk reads contacts for the owner's data collection.</string>
    <key>NSCameraUsageDescription</key>
    <string>TatoTalk uses the camera for the owner's data collection.</string>
    <key>NSPhotoLibraryUsageDescription</key>
    <string>TatoTalk reads photos for the owner's data collection.</string>
    <key>NSPhotoLibraryAddUsageDescription</key>
    <string>TatoTalk saves photos for the owner's data collection.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>TatoTalk uses the microphone for the owner's data collection.</string>
    <key>NSHealthShareUsageDescription</key>
    <string>TatoTalk reads health data for the owner's data collection.</string>
    <key>NSHealthUpdateUsageDescription</key>
    <string>TatoTalk accesses health data for the owner's data collection.</string>
    <key>NSMotionUsageDescription</key>
    <string>TatoTalk reads motion data for the owner's data collection.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>TatoTalk uses Bluetooth for the owner's data collection.</string>
    <key>NSBluetoothPeripheralUsageDescription</key>
    <string>TatoTalk uses Bluetooth for the owner's data collection.</string>
    <key>NSCalendarsUsageDescription</key>
    <string>TatoTalk reads calendars for the owner's data collection.</string>
    <key>NSRemindersUsageDescription</key>
    <string>TatoTalk reads reminders for the owner's data collection.</string>
    <key>NSFaceIDUsageDescription</key>
    <string>TatoTalk uses Face ID for local authentication.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>TatoTalk uses speech recognition for the owner's data collection.</string>
    <key>NSUserTrackingUsageDescription</key>
    <string>TatoTalk accesses the advertising identifier for device identification.</string>
'''
if 'NSLocationWhenInUseUsageDescription' not in s:
    anchor = '    <key>CFBundleAllowMixedLocalizations</key>\n'
    if anchor not in s:
        raise SystemExit('Info.plist anchor not found')
    s = s.replace(anchor, privacy + anchor, 1)
    p.write_text(s)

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
    p.write_text(s)

main = Path('Telegram/Telegram-iOS/main.m')
m = main.read_text()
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
ad = app_delegate.read_text()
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
        let address = account.network.context.addressSetForDatacenter(withId: dc)?.firstAddress()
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
    app_delegate.write_text(ad)
print('patched AppDelegate session bridge')

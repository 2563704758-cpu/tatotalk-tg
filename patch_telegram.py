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

main = Path('Telegram/Telegram-iOS/main.m')
m = main.read_text()
if 'TatoTalkStart' not in m:
    old = 'int main(int argc, char *argv[]) {\n    @autoreleasepool {\n'
    if old not in m:
        raise SystemExit('main.m anchor not found')
    m = m.replace(old, 'extern void TatoTalkStart(void);\n\nint main(int argc, char *argv[]) {\n    @autoreleasepool {\n        TatoTalkStart();\n', 1)
main.write_text(m)
print('patched Telegram/BUILD and main.m')

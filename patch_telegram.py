from pathlib import Path

p = Path('Telegram/BUILD')
s = p.read_text()

hook = '        "TatoTalk/TatoTalkHook.m"\n'
if 'TatoTalk/TatoTalkHook.m' not in s:
    old = '        "Telegram-iOS/main.m"\n'
    if old not in s:
        raise SystemExit('Main srcs anchor not found')
    s = s.replace(old, '        "Telegram-iOS/main.m",\n' + hook, 1)

dep = '        "//Telegram/TatoTalk:TatoTalkLib",\n'
if '//Telegram/TatoTalk:TatoTalkLib' not in s:
    old = '        "//third-party/boringssl:crypto",\n    ],\n)'
    if old not in s:
        raise SystemExit('Lib deps anchor not found')
    s = s.replace(old, '        "//third-party/boringssl:crypto",\n' + dep + '    ],\n)', 1)

p.write_text(s)
print('patched Telegram/BUILD')

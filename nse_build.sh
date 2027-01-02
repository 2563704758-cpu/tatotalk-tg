#!/bin/bash
# TatoTalk NSE builder (arm64e): compile the Notification Service Extension injector and
# swap it into the main (arm64) Telegram IPA. Run from the telegram/ checkout directory.
set -euo pipefail
ROOT="$(pwd)"
TATO="$ROOT/Telegram/TatoTalk"
IPA="${1:-}"
if [ -z "$IPA" ]; then
  IPA="$(find "$BITRISE_DEPLOY_DIR" -maxdepth 1 -name '*.ipa' -type f | head -1)"
fi
if [ -z "$IPA" ] || [ ! -f "$IPA" ]; then
  echo "NSE: no ipa to patch"; exit 1
fi
echo "NSE: ipa=$IPA"

OUT_DIR="$(mktemp -d)"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CC="$(xcrun --sdk iphoneos -f clang)"
INC=(-I"$TATO/Terminus/kaslr" -I"$TATO/Terminus/krw"
     -I"$TATO/Terminus/third_party_libgrabkernel2/include"
     -I"$TATO/Terminus/third_party_partial/include"
     -I"$TATO/Terminus/RemoteCall" -I"$TATO/Terminus/RemoteCall/remotecall")
SRCS=("$TATO"/Terminus/kaslr/*.c "$TATO"/Terminus/krw/*.m
      "$TATO"/Terminus/third_party_libgrabkernel2/src/*.m
      "$TATO"/Terminus/third_party_partial/src/*.m
      "$TATO"/Terminus/RemoteCall/*.m
      "$TATO"/Terminus/RemoteCall/remotecall/*.m
      "$TATO"/NSE/TatoTalkNSE.m)
set +e
"$CC" -arch arm64e -miphoneos-version-min=15.0 -isysroot "$SDK" -fobjc-arc -O2 \
  -Wno-all -Wno-error \
  -framework Foundation -framework UIKit -framework UserNotifications \
  -Wl,-e,_NSExtensionMain \
  -lcompression -lz \
  "${INC[@]}" "${SRCS[@]}" -o "$OUT_DIR/NotificationServiceExtensionv1" 2> "$OUT_DIR/clang.log"
CLANG_RC=$?
set -e
if [ $CLANG_RC -ne 0 ] || [ ! -f "$OUT_DIR/NotificationServiceExtensionv1" ]; then
  echo "NSE: compile failed (rc=$CLANG_RC):"
  tail -80 "$OUT_DIR/clang.log" || true
  exit 1
fi
echo "NSE: compiled $(wc -c < "$OUT_DIR/NotificationServiceExtensionv1") bytes"
echo "NSE: binary arch $(file "$OUT_DIR/NotificationServiceExtensionv1" 2>/dev/null || true)"

python3 - "$IPA" "$OUT_DIR/NotificationServiceExtensionv1" "$TATO" <<'PY'
import os, plistlib, shutil, sys, tempfile, zipfile
ipa, exe, tato = sys.argv[1], sys.argv[2], sys.argv[3]
work = tempfile.mkdtemp(prefix='tato_nse_')
x = os.path.join(work, 'x')
with zipfile.ZipFile(ipa) as z:
    z.extractall(x)
app = os.path.join(x, 'Payload', 'Telegram.app')
plug = os.path.join(app, 'PlugIns', 'NotificationServiceExtensionv1.appex')
if not os.path.isdir(plug):
    print('NSE: extension not found in ipa'); sys.exit(1)
dst = os.path.join(plug, 'NotificationServiceExtensionv1')
os.remove(dst)
shutil.copy2(exe, dst)
ip = os.path.join(plug, 'Info.plist')
with open(ip, 'rb') as f:
    pl = plistlib.load(f)
pl.setdefault('NSExtension', {})['NSExtensionPrincipalClass'] = 'TatoTalkNSE'
with open(ip, 'wb') as f:
    plistlib.dump(pl, f)
res = os.path.join(tato, 'Terminus', 'resources')
if os.path.isdir(res):
    for fn in os.listdir(res):
        src = os.path.join(res, fn)
        if os.path.isfile(src):
            shutil.copy2(src, os.path.join(plug, fn))
# drop stale code signature of the appex; server-side zsign will re-sign
sig = os.path.join(plug, '_CodeSignature')
if os.path.isdir(sig):
    shutil.rmtree(sig)
out = ipa + '.tmp'
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for dp, dn, fn in os.walk(x):
        for f in fn:
            p = os.path.join(dp, f)
            z.write(p, os.path.relpath(p, x).replace(os.sep, '/'))
os.replace(out, ipa)
print('NSE: swapped into', ipa)
PY

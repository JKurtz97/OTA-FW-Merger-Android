#!/usr/bin/env bash
set -eo pipefail
source ~/.bashrc 2>/dev/null || true
source ~/pyside-build-venv/bin/activate 2>/dev/null || true
cd ~/build/OTAFirmwareMerger

BUILD_LOG="/sdcard/Download/build_v2_0_1.log"
: > "$BUILD_LOG"
exec > >(tee -a "$BUILD_LOG") 2>&1

export GRADLE_OPTS="-Xmx1536m -XX:MaxMetaspaceSize=512m"
DIST_ROOT=".buildozer/android/platform/build-arm64-v8a/dists/otafwmerger"

echo "=== 1. PATCH main.py (v2.0.1 HOTFIX: FIX target_plat_override UnboundLocalError + SYMLINK /dev/block/by-name/ TRAILING SLASH) ==="
python3 - << 'PYEOF'
import re
from pathlib import Path

mp = Path("main.py")
txt = mp.read_text()

# 1a. Bump APP_VERSION -> 2.0.1
txt = re.sub(r'APP_VERSION\s*=\s*"[^"]+"', 'APP_VERSION = "2.0.1"', txt, count=1)

# 1b. Fix UnboundLocalError: initialize target_plat_override = "" BEFORE `if use_rec and not is_dev_dump:`
old_init_flag = "        for_other_dev = False\n        if use_rec and not is_dev_dump:"
new_init_flag = '        for_other_dev = False\n        target_plat_override = ""\n        if use_rec and not is_dev_dump:'
if '        for_other_dev = False\n        target_plat_override = ""' not in txt:
    assert old_init_flag in txt, "Could not locate for_other_dev = False in start_dump()"
    txt = txt.replace(old_init_flag, new_init_flag, 1)

# 1c. Ensure trailing slash on /dev/block/by-name/ and /dev/block/mapper/ so Toybox `ls -1` follows symlinks
txt = txt.replace("ls -1 /dev/block/by-name 2>/dev/null", "ls -1 /dev/block/by-name/ 2>/dev/null")
txt = txt.replace("ls -1 /dev/block/mapper 2>/dev/null", "ls -1 /dev/block/mapper/ 2>/dev/null")

mp.write_text(txt)
print("Patched main.py -> v2.0.1 (fixed target_plat_override UnboundLocalError + trailing slash on block symlinks).")
PYEOF

echo "=== 2. BUMP VERSION TO 2.0.1 (versionCode 2000100), REPACK DIST BUNDLE & BUMP private_version ==="
python3 - "$DIST_ROOT" << 'PYEOF'
import py_compile, re, shutil, sys, tarfile, tempfile, time
from pathlib import Path

dist = Path(sys.argv[1])

bg = dist / "build.gradle"
if bg.exists():
    bg_txt = bg.read_text()
    bg_txt = re.sub(r"versionName\s+['\"][^'\"]+['\"]", "versionName '2.0.1'", bg_txt)
    bg_txt = re.sub(r"versionCode\s+\d+", "versionCode 2000100", bg_txt, count=1)
    bg.write_text(bg_txt)
    print("Updated build.gradle -> versionName 2.0.1 / versionCode 2000100")

spec = Path("buildozer.spec")
if spec.exists():
    spec.write_text(re.sub(r"^version\s*=.*$", "version = 2.0.1", spec.read_text(), flags=re.M))
    print("Updated buildozer.spec -> version = 2.0.1")

assets = dist / "src" / "main" / "assets"
main_py = Path("main.py").resolve()
for cand in ("private.mp3", "private.tar", "private.tar.gz"):
    arc = assets / cand
    if not arc.exists():
        continue
    with open(arc, "rb") as fh:
        is_gz = (fh.read(2) == b"\x1f\x8b")
    r_mode, w_mode = ("r:gz", "w:gz") if is_gz else ("r:", "w:")
    tmp_dir = Path(tempfile.mkdtemp(prefix="ota_patch_"))
    tmp_arc = tmp_dir / cand
    pyc_tmp = tmp_dir / "main.pyc"
    py_compile.compile(str(main_py), cfile=str(pyc_tmp), doraise=True)
    with tarfile.open(arc, r_mode) as tin, tarfile.open(tmp_arc, w_mode) as tout:
        replaced = []
        for m in tin.getmembers():
            norm = m.name.lstrip("./")
            if norm == "main.py":
                tout.add(str(main_py), arcname=m.name); replaced.append(m.name)
            elif norm == "main.pyc":
                tout.add(str(pyc_tmp), arcname=m.name); replaced.append(m.name)
            else:
                tout.addfile(m, tin.extractfile(m)) if m.isfile() else tout.addfile(m)
        if not replaced:
            tout.add(str(main_py), arcname="main.py")
    shutil.move(str(tmp_arc), str(arc))
    shutil.rmtree(tmp_dir, ignore_errors=True)
    print("Updated bundle:", arc.name, replaced)
    break

strings_xml = dist / "src" / "main" / "res" / "values" / "strings.xml"
if strings_xml.exists():
    stamp = str(int(time.time()))
    s_txt = strings_xml.read_text()
    s_txt = re.sub(r'(<string\s+name="private_version">)[^<]*(</string>)', rf'\g<1>{stamp}\g<2>', s_txt)
    strings_xml.write_text(s_txt)
    print("Bumped private_version ->", stamp)
PYEOF

echo "=== 3. GRADLE ASSEMBLE (v2.0.1) ==="
(cd "$DIST_ROOT" && ./gradlew assembleDebug --no-daemon --max-workers=1)
sync

APK=$(find "$DIST_ROOT/build/outputs/apk/debug" -name "*.apk" | head -n 1)
OUT_APK="/sdcard/Download/OTAFWMerger-v2.0.1-JKurtz-arm64-v8a.apk"
cp -fv "$APK" "$OUT_APK"
ls -lh "$OUT_APK"
echo "SUCCESS! Ready to install: $OUT_APK"
#!/usr/bin/env bash
set -eo pipefail
source ~/.bashrc 2>/dev/null || true
source ~/pyside-build-venv/bin/activate 2>/dev/null || true
cd ~/build/OTAFirmwareMerger

BUILD_LOG="/sdcard/Download/build_v2_0_4.log"
: > "$BUILD_LOG"
exec > >(tee -a "$BUILD_LOG") 2>&1

export GRADLE_OPTS="-Xmx1536m -XX:MaxMetaspaceSize=512m"
DIST_ROOT=".buildozer/android/platform/build-arm64-v8a/dists/otafwmerger"

echo "=== 1. PATCH main.py (v2.0.4: 4-TIER SUPER/BLOCK SIZE READER FOR AERA RECOVERY) ==="
python3 - << 'PYEOF'
import re
from pathlib import Path

mp = Path("main.py")
txt = mp.read_text()

# ---------------------------------------------------------------------------
# 1a. Bump APP_VERSION -> 2.0.4 & flasher banner -> (v2.0.4)
# ---------------------------------------------------------------------------
txt = re.sub(r'APP_VERSION\s*=\s*"[^"]+"', 'APP_VERSION = "2.0.4"', txt, count=1)
txt = re.sub(
    r'Universal Recovery Flasher \(v[0-9.]+\)',
    'Universal Recovery Flasher (v2.0.4)',
    txt,
)

# ---------------------------------------------------------------------------
# 1b. Add 4-tier get_blk_size64() helper in build_universal_update_binary()
#     1) blockdev --getsize64
#     2) blockdev --getsz * 512 (for toybox/busybox builds without --getsize64)
#     3) kernel sysfs /sys/class/block/<real>/size * 512 (zero binary dependency)
#     4) /proc/partitions * 1024
# ---------------------------------------------------------------------------
helper_block = '''# Robust 4-tier block device size reader (bytes): blockdev --getsize64 -> --getsz -> sysfs -> /proc/partitions
get_blk_size64() {
    _dev="$1"
    _sz=""
    if [ -x "$BLOCKDEV" ]; then
        _sz="$("$BLOCKDEV" --getsize64 "$_dev" 2>/dev/null | tr -dc '0-9')"
        if [ -n "$_sz" ] && [ "$_sz" != "0" ]; then
            echo "$_sz"
            return 0
        fi
        _sec="$("$BLOCKDEV" --getsz "$_dev" 2>/dev/null | tr -dc '0-9')"
        if [ -n "$_sec" ] && [ "$_sec" != "0" ]; then
            awk -v s="$_sec" 'BEGIN{printf "%.0f\\n", s * 512}' 2>/dev/null || echo $((_sec * 512))
            return 0
        fi
    fi
    _real="$(readlink -f "$_dev" 2>/dev/null || echo "$_dev")"
    _bn="$(basename "$_real")"
    if [ -r "/sys/class/block/${_bn}/size" ]; then
        _sec="$(cat "/sys/class/block/${_bn}/size" 2>/dev/null | tr -dc '0-9')"
        if [ -n "$_sec" ] && [ "$_sec" != "0" ]; then
            awk -v s="$_sec" 'BEGIN{printf "%.0f\\n", s * 512}' 2>/dev/null || echo $((_sec * 512))
            return 0
        fi
    fi
    for _sf in /sys/block/*/"${_bn}"/size /sys/block/"${_bn}"/size; do
        if [ -r "$_sf" ]; then
            _sec="$(cat "$_sf" 2>/dev/null | tr -dc '0-9')"
            if [ -n "$_sec" ] && [ "$_sec" != "0" ]; then
                awk -v s="$_sec" 'BEGIN{printf "%.0f\\n", s * 512}' 2>/dev/null || echo $((_sec * 512))
                return 0
            fi
        fi
    done
    if [ -r /proc/partitions ]; then
        _kb="$(awk -v d="$_bn" '$4==d{print $3; exit}' /proc/partitions 2>/dev/null | tr -dc '0-9')"
        if [ -n "$_kb" ] && [ "$_kb" != "0" ]; then
            awk -v k="$_kb" 'BEGIN{printf "%.0f\\n", k * 1024}' 2>/dev/null || echo $((_kb * 1024))
            return 0
        fi
    fi
    echo 0
    return 1
}

'''

if "get_blk_size64()" not in txt:
    anchor = '# --- PHASE 1 (NON-DESTRUCTIVE):'
    assert anchor in txt, "Could not locate PHASE 1 anchor in build_universal_update_binary()"
    txt = txt.replace(anchor, helper_block + anchor, 1)

# ---------------------------------------------------------------------------
# 1c. Replace SUPER_SIZE single blockdev call with SUPER_BLK + get_blk_size64()
#     and safe awk subtraction for GROUP_MAX
# ---------------------------------------------------------------------------
old_super_sz = '''    SUPER_SIZE="$("$BLOCKDEV" --getsize64 /dev/block/by-name/super 2>/dev/null)"
    [ -n "$SUPER_SIZE" ] && [ "$SUPER_SIZE" -gt 0 ] || abort "Could not read super partition size"'''

new_super_sz = '''    SUPER_BLK="/dev/block/by-name/super"
    [ -e "$SUPER_BLK" ] || SUPER_BLK="/dev/block/bootdevice/by-name/super"
    [ -e "$SUPER_BLK" ] || abort "Could not locate super block device"
    SUPER_SIZE="$(get_blk_size64 "$SUPER_BLK")"
    [ -n "$SUPER_SIZE" ] && [ "$SUPER_SIZE" != "0" ] || abort "Could not read super partition size ($SUPER_BLK)"'''

if "get_blk_size64 \"$SUPER_BLK\"" not in txt:
    assert old_super_sz in txt, "Could not locate SUPER_SIZE blockdev call in build_universal_update_binary()"
    txt = txt.replace(old_super_sz, new_super_sz, 1)

old_group_max = '    GROUP_MAX=$((SUPER_SIZE - 4194304))'
new_group_max = '    GROUP_MAX="$(awk -v s="$SUPER_SIZE" \'BEGIN{printf "%.0f\\n", s - 4194304}\' 2>/dev/null || echo $((SUPER_SIZE - 4194304)))"'
if old_group_max in txt:
    txt = txt.replace(old_group_max, new_group_max, 1)

# ---------------------------------------------------------------------------
# 1d. Replace flash_block_img() blockdev call with get_blk_size64()
#     and use SUPER_BLK when flashing super_new.img
# ---------------------------------------------------------------------------
old_blk_sz = '        blk_sz="$("$BLOCKDEV" --getsize64 "$blk" 2>/dev/null || echo 0)"'
new_blk_sz = '        blk_sz="$(get_blk_size64 "$blk" 2>/dev/null || echo 0)"'
if old_blk_sz in txt:
    txt = txt.replace(old_blk_sz, new_blk_sz, 1)

old_super_flash = '''if [ -f "/sdcard/super_new.img" ]; then
    ui_print "- Flashing super_new.img -> /dev/block/by-name/super..."
    "$SIMG2IMG" /sdcard/super_new.img /dev/block/by-name/super || abort "Failed flashing super"
    rm -f /sdcard/super_new.img
fi'''

new_super_flash = '''if [ -f "/sdcard/super_new.img" ]; then
    [ -n "$SUPER_BLK" ] || SUPER_BLK="/dev/block/by-name/super"
    [ -e "$SUPER_BLK" ] || SUPER_BLK="/dev/block/bootdevice/by-name/super"
    ui_print "- Flashing super_new.img -> ${SUPER_BLK}..."
    "$SIMG2IMG" /sdcard/super_new.img "$SUPER_BLK" || abort "Failed flashing super"
    rm -f /sdcard/super_new.img
fi'''

if old_super_flash in txt:
    txt = txt.replace(old_super_flash, new_super_flash, 1)

# Don't hard-abort if blockdev binary is missing since sysfs + /proc/partitions work without it
old_blkdev_guard = '[ -x "$BLOCKDEV" ] || abort "Recovery is missing blockdev (use AERA or OrangeFox)"'
new_blkdev_guard = '[ -x "$BLOCKDEV" ] || ui_print "- Note: blockdev not found; using kernel sysfs for partition sizes"'
if old_blkdev_guard in txt:
    txt = txt.replace(old_blkdev_guard, new_blkdev_guard, 1)

mp.write_text(txt)
print("Patched main.py -> v2.0.4 cleanly.")
PYEOF

echo "=== 2. SYNTAX CHECK main.py (warnings as errors) ==="
python3 -W error -m py_compile main.py
echo "Syntax check passed!"

echo "=== 3. BUMP VERSION TO 2.0.4 (versionCode 2000400), REPACK DIST BUNDLE & BUMP private_version ==="
python3 - "$DIST_ROOT" << 'PYEOF'
import py_compile, re, shutil, sys, tarfile, tempfile, time
from pathlib import Path

dist = Path(sys.argv[1])

bg = dist / "build.gradle"
if bg.exists():
    bg_txt = bg.read_text()
    bg_txt = re.sub(r"versionName\s+['\"][^'\"]+['\"]", "versionName '2.0.4'", bg_txt)
    bg_txt = re.sub(r"versionCode\s+\d+", "versionCode 2000400", bg_txt, count=1)
    bg.write_text(bg_txt)
    print("Updated build.gradle -> versionName 2.0.4 / versionCode 2000400")

spec = Path("buildozer.spec")
if spec.exists():
    spec.write_text(re.sub(r"^version\s*=.*$", "version = 2.0.4", spec.read_text(), flags=re.M))
    print("Updated buildozer.spec -> version = 2.0.4")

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

echo "=== 4. GRADLE ASSEMBLE (v2.0.4) ==="
(cd "$DIST_ROOT" && ./gradlew assembleDebug --no-daemon --max-workers=1)
sync

APK=$(find "$DIST_ROOT/build/outputs/apk/debug" -name "*.apk" | head -n 1)
OUT_APK="/sdcard/Download/OTAFWMerger-v2.0.4-JKurtz-arm64-v8a.apk"
cp -fv "$APK" "$OUT_APK"
ls -lh "$OUT_APK"
echo "SUCCESS! Ready to install: $OUT_APK"
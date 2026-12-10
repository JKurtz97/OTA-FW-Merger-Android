#!/usr/bin/env bash
set -eo pipefail
source ~/.bashrc 2>/dev/null || true
source ~/pyside-build-venv/bin/activate 2>/dev/null || true
cd ~/build/OTAFirmwareMerger

BUILD_LOG="/sdcard/Download/build_v2_0_3.log"
: > "$BUILD_LOG"
exec > >(tee -a "$BUILD_LOG") 2>&1

export GRADLE_OPTS="-Xmx1536m -XX:MaxMetaspaceSize=512m"
DIST_ROOT=".buildozer/android/platform/build-arm64-v8a/dists/otafwmerger"

echo "=== 1. PATCH main.py (v2.0.3: FIX AERA SUPER REPACK, lpdump HANG, ROOT BIN PermissionError & OS_FILES_HERE BASE EXTRACT) ==="
python3 - << 'PYEOF'
import re
from pathlib import Path

mp = Path("main.py")
txt = mp.read_text()

# ---------------------------------------------------------------------------
# 1a. Bump APP_VERSION -> 2.0.3
# ---------------------------------------------------------------------------
txt = re.sub(r'APP_VERSION\s*=\s*"[^"]+"', 'APP_VERSION = "2.0.3"', txt, count=1)

# ---------------------------------------------------------------------------
# 1b. FIX #1 (CRITICAL): AERA recovery update-binary partition classification
#     - Check is_logical_part "$part" BEFORE /dev/block/by-name/${part} so AERA's
#       mapped dynamic symlinks (/dev/block/by-name/my_product, etc.) are NEVER
#       misclassified as physical partitions.
#     - Guard remaining /dev/block/by-name/${part} symlinks with readlink -f
#       against dm-*/mapper/* targets.
#     - Read /dev/block/mapper/ FIRST (instant) and META_GROUP_NAME FIRST so
#       AERA's broken lpdumpd (missing libfs_mgr_binder.so) doesn't hang 23s+.
# ---------------------------------------------------------------------------
old_live_logical = '''# Collect live logical partition names: lpdump (if present) -> /dev/block/mapper/ fallback
LIVE_LOGICAL=""
if [ -e "/dev/block/by-name/super" ] && command -v lpdump >/dev/null 2>&1; then
    LIVE_LOGICAL="$(lpdump /dev/block/by-name/super 2>/dev/null | awk '/Name:/{gsub(/_a$|_b$/,"",$2); print $2}' | sort -u | tr '\\n' ' ')"
fi
if [ -z "$LIVE_LOGICAL" ] && [ -d "/dev/block/mapper" ]; then
    for m in /dev/block/mapper/*; do
        [ -e "$m" ] || continue
        bn="$(basename "$m")"
        case "$bn" in
            control|userdata*|metadata*|*-cow|*-verity|*_verity) continue ;;
        esac
        bn="$(echo "$bn" | sed -E 's/(_a|_b)$//')"
        LIVE_LOGICAL="$LIVE_LOGICAL $bn"
    done
fi'''

new_live_logical = '''# Collect live logical partition names: /dev/block/mapper/ FIRST (instant; avoids broken lpdumpd binder hang) -> lpdump fallback
LIVE_LOGICAL=""
if [ -d "/dev/block/mapper" ]; then
    for m in /dev/block/mapper/*; do
        [ -e "$m" ] || continue
        bn="$(basename "$m")"
        case "$bn" in
            control|by-uuid|userdata*|metadata*|hybridswap*|com.android.*|*.apex*|*-cow|*-verity|*_verity) continue ;;
        esac
        bn="$(echo "$bn" | sed -E 's/(_a|_b)$//')"
        LIVE_LOGICAL="$LIVE_LOGICAL $bn"
    done
fi
if [ -z "$LIVE_LOGICAL" ] && [ -e "/dev/block/by-name/super" ] && command -v lpdump >/dev/null 2>&1; then
    if command -v timeout >/dev/null 2>&1; then
        LIVE_LOGICAL="$(timeout 3 lpdump /dev/block/by-name/super 2>/dev/null | awk '/Name:/{gsub(/_a$|_b$/,"",$2); print $2}' | sort -u | tr '\\n' ' ')"
    else
        LIVE_LOGICAL="$(lpdump /dev/block/by-name/super 2>/dev/null | awk '/Name:/{gsub(/_a$|_b$/,"",$2); print $2}' | sort -u | tr '\\n' ' ')"
    fi
fi'''

if "avoids broken lpdumpd binder hang" not in txt:
    assert old_live_logical in txt, "Could not locate LIVE_LOGICAL block in build_universal_update_binary()"
    txt = txt.replace(old_live_logical, new_live_logical, 1)

old_classify = '''# Classify planned physical vs logical partitions BEFORE touching any block device
PLANNED_PHYS=""
PLANNED_LOGICAL=""
for entry in $IMG_LIST; do
    fn="${entry#${FILES_DIR}/}"
    part="${fn%.img}"
    if [ "$IS_AB" = "1" ] && [ -e "/dev/block/by-name/${part}_a" ]; then
        PLANNED_PHYS="$PLANNED_PHYS $entry"
    elif [ -e "/dev/block/by-name/${part}" ] && [ "$part" != "super" ]; then
        PLANNED_PHYS="$PLANNED_PHYS $entry"
    elif is_logical_part "$part"; then
        PLANNED_LOGICAL="$PLANNED_LOGICAL $entry"
    else
        ui_print "  - Will skip ${part}.img (not present on this device)"
    fi
done'''

new_classify = '''# Classify planned physical vs logical partitions BEFORE touching any block device
# CRITICAL: Check is_logical_part FIRST so AERA/TWRP /dev/block/by-name/<logical> symlinks
# are ALWAYS routed to Phase 1 lpmake super repack instead of raw physical dd!
PLANNED_PHYS=""
PLANNED_LOGICAL=""
for entry in $IMG_LIST; do
    fn="${entry#${FILES_DIR}/}"
    part="${fn%.img}"
    if [ "$part" = "super" ]; then
        continue
    elif is_logical_part "$part"; then
        PLANNED_LOGICAL="$PLANNED_LOGICAL $entry"
    elif [ "$IS_AB" = "1" ] && [ -e "/dev/block/by-name/${part}_a" ]; then
        PLANNED_PHYS="$PLANNED_PHYS $entry"
    elif [ -e "/dev/block/by-name/${part}" ]; then
        real_blk="$(readlink -f "/dev/block/by-name/${part}" 2>/dev/null || echo "")"
        case "$real_blk" in
            */dm-*|*/mapper/*)
                PLANNED_LOGICAL="$PLANNED_LOGICAL $entry" ;;
            *)
                PLANNED_PHYS="$PLANNED_PHYS $entry" ;;
        esac
    else
        ui_print "  - Will skip ${part}.img (not present on this device)"
    fi
done'''

if "Check is_logical_part FIRST" not in txt:
    assert old_classify in txt, "Could not locate PLANNED_PHYS / PLANNED_LOGICAL classification block"
    txt = txt.replace(old_classify, new_classify, 1)

old_group_base = '''    GROUP_BASE=""
    if command -v lpdump >/dev/null 2>&1; then
        GROUP_BASE="$(lpdump /dev/block/by-name/super 2>/dev/null | awk '/Name:/{g=$2} /Maximum size:/{if (g != "default") {sub(/_a$|_b$/,"",g); print g; exit}}')"
    fi
    [ -z "$GROUP_BASE" ] && [ -n "$META_GROUP_NAME" ] && GROUP_BASE="$META_GROUP_NAME"'''

new_group_base = '''    GROUP_BASE=""
    [ -n "$META_GROUP_NAME" ] && GROUP_BASE="$META_GROUP_NAME"
    if [ -z "$GROUP_BASE" ] && command -v lpdump >/dev/null 2>&1; then
        if command -v timeout >/dev/null 2>&1; then
            GROUP_BASE="$(timeout 3 lpdump /dev/block/by-name/super 2>/dev/null | awk '/Name:/{g=$2} /Maximum size:/{if (g != "default") {sub(/_a$|_b$/,"",g); print g; exit}}')"
        else
            GROUP_BASE="$(lpdump /dev/block/by-name/super 2>/dev/null | awk '/Name:/{g=$2} /Maximum size:/{if (g != "default") {sub(/_a$|_b$/,"",g); print g; exit}}')"
        fi
    fi'''

if old_group_base in txt:
    txt = txt.replace(old_group_base, new_group_base, 1)

# ---------------------------------------------------------------------------
# 1c. FIX #2: _run_cmd() SELinux PermissionError on /data/local/tmp/otafwmerger_bins/*
#     Auto-route /data/local/tmp/* binaries through su -c and catch PermissionError.
# ---------------------------------------------------------------------------
new_run_cmd = '''    def _run_cmd(self, cmd, cwd=None, allow_root_fallback=False):
        import shlex
        self.log.emit(f"$ {' '.join(cmd)}\\n")
        run_cwd = cwd or self.work_dir
        has_su = bool(shutil.which("su"))
        needs_su = has_su and bool(cmd) and str(cmd[0]).startswith("/data/local/tmp/")

        def _exec_via_su():
            quoted = " ".join(shlex.quote(str(c)) for c in cmd)
            su_cmd = ["su", "-c", f"cd {shlex.quote(str(run_cwd))} && {quoted}"]
            proc_su = subprocess.Popen(
                su_cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                cwd=run_cwd, text=True,
            )
            for ln in proc_su.stdout:
                self.log.emit(ln)
            return proc_su.wait()

        if needs_su:
            rc = _exec_via_su()
            if rc != 0:
                raise RuntimeError(f"Command failed (exit {rc}): {cmd[0]}")
            return

        out_lines = []
        try:
            proc = subprocess.Popen(
                cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                cwd=run_cwd, text=True,
            )
            for line in proc.stdout:
                out_lines.append(line)
                self.log.emit(line)
            rc = proc.wait()
        except PermissionError:
            if has_su:
                self.log.emit("SELinux blocked direct exec; retrying via su...\\n")
                rc = _exec_via_su()
            else:
                raise
        if rc != 0 and allow_root_fallback and has_su:
            joined = "".join(out_lines)
            if "CANNOT LINK EXECUTABLE" in joined or "not found" in joined or rc in (126, 127):
                self.log.emit("Retrying via su...\\n")
                rc = _exec_via_su()
        if rc != 0:
            raise RuntimeError(f"Command failed (exit {rc}): {cmd[0]}")

'''

if "SELinux blocked direct exec" not in txt:
    pat = re.compile(r'    def _run_cmd\(self, cmd, cwd=None, allow_root_fallback=False\):.*?(?=\n    def )', re.S)
    m = pat.search(txt)
    assert m, "Could not locate _run_cmd() method in main.py"
    txt = txt[:m.start()] + new_run_cmd.rstrip("\n") + txt[m.end():]

# ---------------------------------------------------------------------------
# 1d. FIX #3: DumpWorker.run() base MergedOTAFlasher/SuperHybrid ZIP extraction
#     Match OS_FILES_HERE, COS_FILES_HERE, and OOS_FILES_HERE, and abort if 0
#     partition images were extracted instead of silently continuing!
# ---------------------------------------------------------------------------
if "expected OS_FILES_HERE/COS_FILES_HERE/OOS_FILES_HERE" not in txt:
    txt = txt.replace(
        'folder_key = "COS_FILES_HERE" if hyb_mode == "super" else "OOS_FILES_HERE"',
        'folder_keys = ("OS_FILES_HERE", "COS_FILES_HERE", "OOS_FILES_HERE") if hyb_mode == "super" else ("OOS_FILES_HERE", "OS_FILES_HERE")\n                folder_key = folder_keys[0]',
        1,
    )
    txt = txt.replace(
        'folder_keys = ("OS_FILES_HERE", "COS_FILES_HERE") if hyb_mode == "super" else ("OOS_FILES_HERE",)',
        'folder_keys = ("OS_FILES_HERE", "COS_FILES_HERE", "OOS_FILES_HERE") if hyb_mode == "super" else ("OOS_FILES_HERE", "OS_FILES_HERE")',
        1,
    )
    txt = txt.replace(
        'if len(parts) >= 2 and parts[-2].upper() == folder_key and parts[-1].lower().endswith(".img"):',
        'if len(parts) >= 2 and parts[-2].upper() in folder_keys and parts[-1].lower().endswith(".img"):',
        1,
    )
    txt = txt.replace(
        'self.log.emit(f"Extracted {extracted} base partition images from {label_name} archive.\\n")',
        'self.log.emit(f"Extracted {extracted} base partition images from {label_name} archive.\\n")\n                if extracted == 0:\n                    raise RuntimeError(f"Extracted 0 base partition images from {os.path.basename(full_input)} (expected OS_FILES_HERE/COS_FILES_HERE/OOS_FILES_HERE)")',
        1,
    )

# Also update flasher banner version string if present
txt = txt.replace(
    'MergedOTAFlasher Universal Recovery Flasher (v2.0)',
    'MergedOTAFlasher Universal Recovery Flasher (v2.0.3)',
)

mp.write_text(txt)
print("Patched main.py -> v2.0.3 cleanly.")
PYEOF

echo "=== 2. SYNTAX CHECK main.py (warnings as errors) ==="
python3 -W error -m py_compile main.py
echo "Syntax check passed!"

echo "=== 3. BUMP VERSION TO 2.0.3 (versionCode 2000300), REPACK DIST BUNDLE & BUMP private_version ==="
python3 - "$DIST_ROOT" << 'PYEOF'
import py_compile, re, shutil, sys, tarfile, tempfile, time
from pathlib import Path

dist = Path(sys.argv[1])

bg = dist / "build.gradle"
if bg.exists():
    bg_txt = bg.read_text()
    bg_txt = re.sub(r"versionName\s+['\"][^'\"]+['\"]", "versionName '2.0.3'", bg_txt)
    bg_txt = re.sub(r"versionCode\s+\d+", "versionCode 2000300", bg_txt, count=1)
    bg.write_text(bg_txt)
    print("Updated build.gradle -> versionName 2.0.3 / versionCode 2000300")

spec = Path("buildozer.spec")
if spec.exists():
    spec.write_text(re.sub(r"^version\s*=.*$", "version = 2.0.3", spec.read_text(), flags=re.M))
    print("Updated buildozer.spec -> version = 2.0.3")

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

echo "=== 4. GRADLE ASSEMBLE (v2.0.3) ==="
(cd "$DIST_ROOT" && ./gradlew assembleDebug --no-daemon --max-workers=1)
sync

APK=$(find "$DIST_ROOT/build/outputs/apk/debug" -name "*.apk" | head -n 1)
OUT_APK="/sdcard/Download/OTAFWMerger-v2.0.3-JKurtz-arm64-v8a.apk"
cp -fv "$APK" "$OUT_APK"
ls -lh "$OUT_APK"
echo "SUCCESS! Ready to install: $OUT_APK"
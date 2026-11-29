#!/usr/bin/env bash
set -eo pipefail
source ~/.bashrc 2>/dev/null || true
source ~/pyside-build-venv/bin/activate 2>/dev/null || true
cd ~/build/OTAFirmwareMerger

BUILD_LOG="/sdcard/Download/build_v2_0_2.log"
: > "$BUILD_LOG"
exec > >(tee -a "$BUILD_LOG") 2>&1

export GRADLE_OPTS="-Xmx1536m -XX:MaxMetaspaceSize=512m"
DIST_ROOT=".buildozer/android/platform/build-arm64-v8a/dists/otafwmerger"

echo "=== 1. PATCH main.py (v2.0.2 HOTFIX: STRICT ACTIVE-SLOT-ONLY DUMP — SKIP sda/LUNs, APEX, hybridswap & NON-SLOTTED PARTITIONS) ==="
python3 - << 'PYEOF'
import re
from pathlib import Path

mp = Path("main.py")
txt = mp.read_text()

# 1a. Bump APP_VERSION -> 2.0.2
txt = re.sub(r'APP_VERSION\s*=\s*"[^"]+"', 'APP_VERSION = "2.0.2"', txt, count=1)

# 1b. Fix _probe_device_meta_root() mapper loop: on A/B devices only include logical partitions ending with active slot
#     and always skip APEX (*.apex*, com.android.*), hybridswap*, by-uuid, -cow, -verity
old_probe_map = '''                for name in map_raw.splitlines():
                    name = name.strip()
                    if not name or name == "control" or name.endswith("-cow") or name.endswith("-verity") or name.endswith("_verity"):
                        continue
                    if slot:
                        if name.endswith(slot):
                            base = name[:-len(slot)]
                        elif name.endswith("_a") or name.endswith("_b"):
                            continue
                        else:
                            base = name
                    else:
                        base = name'''

new_probe_map = '''                for name in map_raw.splitlines():
                    name = name.strip()
                    low = name.lower()
                    if (
                        not name or low in ("control", "by-uuid")
                        or low.startswith("com.android.") or ".apex" in low
                        or low.startswith("hybridswap")
                        or low.endswith("-cow") or low.endswith("-verity") or low.endswith("_verity")
                    ):
                        continue
                    if slot:
                        if not name.endswith(slot):
                            continue
                        base = name[:-len(slot)]
                    else:
                        base = name'''

if 'low.startswith("com.android.")' not in txt:
    assert old_probe_map in txt, "Could not locate _probe_device_meta_root mapper loop"
    txt = txt.replace(old_probe_map, new_probe_map, 1)

# 1c. Fix _dump_device_partitions() phys + mapper loops:
#     On A/B devices, ONLY dump active-slot (*_a or *_b) partitions!
#     This completely eliminates raw UFS LUNs (sda..sdg), ALIGN_TO_128K, hybridswap, ocdt, and all 70+ mounted APEX dm devices!
old_dump_loops = '''        targets = {}
        phys_raw = self._su_read("ls -1 /dev/block/by-name/ 2>/dev/null")
        for name in phys_raw.splitlines():
            name = name.strip()
            if not name:
                continue
            if slot:
                if name.endswith(slot):
                    base = name[:-len(slot)]
                elif name.endswith("_a") or name.endswith("_b"):
                    continue
                else:
                    base = name
            else:
                base = name
            if base.lower() in DUMP_EXCLUDE_PARTITIONS:
                continue
            targets[base] = f"/dev/block/by-name/{name}"

        map_raw = self._su_read("ls -1 /dev/block/mapper/ 2>/dev/null")
        logical_found = []
        for name in map_raw.splitlines():
            name = name.strip()
            if not name or name == "control" or name.endswith("-cow") or name.endswith("-verity") or name.endswith("_verity"):
                continue
            if slot:
                if name.endswith(slot):
                    base = name[:-len(slot)]
                elif name.endswith("_a") or name.endswith("_b"):
                    continue
                else:
                    base = name
            else:
                base = name
            if base.lower() in DUMP_EXCLUDE_PARTITIONS:
                continue
            targets[base] = f"/dev/block/mapper/{name}"
            if base not in logical_found:
                logical_found.append(base)'''

new_dump_loops = '''        targets = {}
        phys_raw = self._su_read("ls -1 /dev/block/by-name/ 2>/dev/null")
        for name in phys_raw.splitlines():
            name = name.strip()
            low = name.lower()
            if not name or re.match(r"^sd[a-z]\\d*$", low) or low.startswith("mmcblk") or low.startswith("loop"):
                continue
            if slot:
                # Strict A/B filter: only dump partitions belonging to the active slot (skips sda, ALIGN_TO_128K, hybridswap, ocdt, etc.)
                if not name.endswith(slot):
                    continue
                base = name[:-len(slot)]
            else:
                base = name
            if base.lower() in DUMP_EXCLUDE_PARTITIONS or not SAFE_PART_RE.match(base):
                continue
            targets[base] = f"/dev/block/by-name/{name}"

        map_raw = self._su_read("ls -1 /dev/block/mapper/ 2>/dev/null")
        logical_found = []
        for name in map_raw.splitlines():
            name = name.strip()
            low = name.lower()
            if (
                not name or low in ("control", "by-uuid")
                or low.startswith("com.android.") or ".apex" in low
                or low.startswith("hybridswap")
                or low.endswith("-cow") or low.endswith("-verity") or low.endswith("_verity")
            ):
                continue
            if slot:
                if not name.endswith(slot):
                    continue
                base = name[:-len(slot)]
            else:
                base = name
            if base.lower() in DUMP_EXCLUDE_PARTITIONS or not SAFE_PART_RE.match(base):
                continue
            targets[base] = f"/dev/block/mapper/{name}"
            if base not in logical_found:
                logical_found.append(base)'''

if 're.match(r"^sd[a-z]\\d*$", low)' not in txt:
    assert old_dump_loops in txt, "Could not locate _dump_device_partitions loops"
    txt = txt.replace(old_dump_loops, new_dump_loops, 1)

mp.write_text(txt)
print("Patched main.py -> v2.0.2 (strict active-slot-only root dump; skips sda/LUNs, APEX, hybridswap & non-slotted partitions).")
PYEOF

echo "=== 2. BUMP VERSION TO 2.0.2 (versionCode 2000200), REPACK DIST BUNDLE & BUMP private_version ==="
python3 - "$DIST_ROOT" << 'PYEOF'
import py_compile, re, shutil, sys, tarfile, tempfile, time
from pathlib import Path

dist = Path(sys.argv[1])

bg = dist / "build.gradle"
if bg.exists():
    bg_txt = bg.read_text()
    bg_txt = re.sub(r"versionName\s+['\"][^'\"]+['\"]", "versionName '2.0.2'", bg_txt)
    bg_txt = re.sub(r"versionCode\s+\d+", "versionCode 2000200", bg_txt, count=1)
    bg.write_text(bg_txt)
    print("Updated build.gradle -> versionName 2.0.2 / versionCode 2000200")

spec = Path("buildozer.spec")
if spec.exists():
    spec.write_text(re.sub(r"^version\s*=.*$", "version = 2.0.2", spec.read_text(), flags=re.M))
    print("Updated buildozer.spec -> version = 2.0.2")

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

echo "=== 3. GRADLE ASSEMBLE (v2.0.2) ==="
(cd "$DIST_ROOT" && ./gradlew assembleDebug --no-daemon --max-workers=1)
sync

APK=$(find "$DIST_ROOT/build/outputs/apk/debug" -name "*.apk" | head -n 1)
OUT_APK="/sdcard/Download/OTAFWMerger-v2.0.2-JKurtz-arm64-v8a.apk"
cp -fv "$APK" "$OUT_APK"
ls -lh "$OUT_APK"
echo "SUCCESS! Ready to install: $OUT_APK"
#!/usr/bin/env bash
set -euo pipefail

BASE_ISO_URL="${1:?Falta URL de la ISO base de lineage-pc-microg}"
RELEASE_TAG="${2:-$(date +%Y%m%d-%H%M)}"
BUILD_STAGE="${BUILD_STAGE:-all}"
WORK_DIR="$(pwd)/work"
mkdir -p "$WORK_DIR/kernel-out" "$WORK_DIR/dist" "$WORK_DIR/keys" "$WORK_DIR/apk-work" "$WORK_DIR/iso-work"

if [ "$BUILD_STAGE" = "all" ] || [ "$BUILD_STAGE" = "kernel" ]; then
  if [ -f "$WORK_DIR/kernel-out/bzImage" ] && [ -d "$WORK_DIR/modules-install/lib/modules" ]; then
    echo "[1-2/7] Usando kernel y módulos cacheados..."
  else
    mkdir -p "$WORK_DIR/out-kernel"
    echo "[1/7] Clonando kernel y aplicando parches IdeaPad 100S..."
    BASE_COMMIT=$(tr -d '[:space:]' < patches/kernel/BASE_COMMIT)
    git init "$WORK_DIR/kernel-pc"
    git -C "$WORK_DIR/kernel-pc" remote add origin https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
    git -C "$WORK_DIR/kernel-pc" fetch --depth 1 origin "$BASE_COMMIT"
    git -C "$WORK_DIR/kernel-pc" checkout FETCH_HEAD
    git -C "$WORK_DIR/kernel-pc" apply "$(pwd)/patches/kernel/0001-ideapad100s-surface-bore.patch"
    cp patches/kernel/ideapad100s_defconfig "$WORK_DIR/out-kernel/.config"

    if [ -n "${PC_SECUREBOOT_KEY_B64:-}" ]; then
      echo "$PC_SECUREBOOT_KEY_B64" | base64 -d > "$WORK_DIR/keys/pc-secureboot.key"
      openssl x509 -inform DER -in keys/ENROLL_THIS_KEY_IN_MOKMANAGER.der -out "$WORK_DIR/keys/pc-secureboot.crt"
      cat "$WORK_DIR/keys/pc-secureboot.key" "$WORK_DIR/keys/pc-secureboot.crt" > "$WORK_DIR/keys/pc-secureboot.pem"
      sed -i "s|^CONFIG_MODULE_SIG_KEY=.*|CONFIG_MODULE_SIG_KEY=\"$WORK_DIR/keys/pc-secureboot.pem\"|" "$WORK_DIR/out-kernel/.config"
    else
      sed -i 's|^CONFIG_MODULE_SIG_KEY=.*|CONFIG_MODULE_SIG_KEY="certs/signing_key.pem"|' "$WORK_DIR/out-kernel/.config"
    fi

    echo "[2/7] Compilando bzImage y módulos..."
    make -C "$WORK_DIR/kernel-pc" O="$WORK_DIR/out-kernel" olddefconfig
    make -C "$WORK_DIR/kernel-pc" O="$WORK_DIR/out-kernel" -j"$(nproc)" bzImage modules
    make -C "$WORK_DIR/kernel-pc" O="$WORK_DIR/out-kernel" INSTALL_MOD_PATH="$WORK_DIR/modules-install" modules_install
    cp "$WORK_DIR/out-kernel/arch/x86/boot/bzImage" "$WORK_DIR/kernel-out/bzImage"
    rm -rf "$WORK_DIR/kernel-pc" "$WORK_DIR/out-kernel"
  fi
  [ "$BUILD_STAGE" = "kernel" ] && exit 0
fi

MOD_REL_DIR=$(find "$WORK_DIR/modules-install/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n 1)

echo "[3/7] Descargando ISO base..."
df -h "$WORK_DIR"
curl -L "$BASE_ISO_URL" -o "$WORK_DIR/base.iso"

echo "[4/7] Remasterizando ISO con kernel y módulos personalizados..."
git clone --depth 1 https://github.com/mateusseiboth/android_device_pc_x86_64.git "$WORK_DIR/device_pc"
sed -i -E "s/(['\"])dumpe2fs\\1,[[:space:]]*(['\"])-h\\2/'debugfs', '-R', 'stats'/g" "$WORK_DIR/device_pc/iso/remaster_iso.py"
python3 "$WORK_DIR/device_pc/iso/remaster_iso.py" \
  "$WORK_DIR/base.iso" \
  "$WORK_DIR/remastered-kernel.iso" \
  --kernel "$WORK_DIR/kernel-out/bzImage" \
  --modules "$MOD_REL_DIR" \
  --work "$WORK_DIR/iso-work"
rm -f "$WORK_DIR/base.iso"

echo "[5/7] Inyectando Vendor_0002_Product_000e.idc y parcheando PcInstaller.apk en system.img..."
xorriso -osirrox on -indev "$WORK_DIR/remastered-kernel.iso" \
  -extract /lineage/system.img "$WORK_DIR/system.img"

debugfs -w -R "dump /system/system_ext/priv-app/PcInstaller/PcInstaller.apk $WORK_DIR/apk-work/orig.apk" "$WORK_DIR/system.img"

python3 - "$WORK_DIR/apk-work" << 'INNER_PY'
import sys, zipfile, zlib, hashlib
from pathlib import Path

work = Path(sys.argv[1])
old_url = b"https://raw.githubusercontent.com/mateusseiboth/lineage-pc-updates/main/"
new_url = b"https://raw.githubusercontent.com/PGK-FelgoKrauz/capiva-build////./main/"
assert len(old_url) == len(new_url) == 72

with zipfile.ZipFile(work / "orig.apk", "r") as zin, \
     zipfile.ZipFile(work / "unsigned.apk", "w", zipfile.ZIP_DEFLATED) as zout:
    for item in zin.infolist():
        data = zin.read(item.filename)
        if item.filename.startswith("META-INF/"):
            continue
        if item.filename.startswith("classes") and item.filename.endswith(".dex") and old_url in data:
            raw = bytearray(data.replace(old_url, new_url))
            raw[12:32] = hashlib.sha1(raw[32:]).digest()
            raw[8:12] = zlib.adler32(raw[12:]).to_bytes(4, "little")
            data = bytes(raw)
        if item.filename == "resources.arsc" or item.filename.endswith(".so"):
            item.compress_type = zipfile.ZIP_STORED
        zout.writestr(item, data)
INNER_PY

curl -fL "https://android.googlesource.com/platform/build/+/refs/heads/main/target/product/security/platform.pk8?format=TEXT" | base64 -d > "$WORK_DIR/apk-work/platform.pk8"
curl -fL "https://android.googlesource.com/platform/build/+/refs/heads/main/target/product/security/platform.x509.pem?format=TEXT" | base64 -d > "$WORK_DIR/apk-work/platform.x509.pem"

APKSIGNER=$(find /usr/lib/android-sdk /opt/android-sdk -name "apksigner" 2>/dev/null | head -n1 || command -v apksigner)
"$APKSIGNER" sign --key "$WORK_DIR/apk-work/platform.pk8" --cert "$WORK_DIR/apk-work/platform.x509.pem" \
  --out "$WORK_DIR/apk-work/patched.apk" "$WORK_DIR/apk-work/unsigned.apk"

debugfs -w "$WORK_DIR/system.img" << DEBUGFS_EOF
cd /system/vendor/usr/idc
rm Vendor_0002_Product_000e.idc
write patches/device/Vendor_0002_Product_000e.idc Vendor_0002_Product_000e.idc
set_inode_field Vendor_0002_Product_000e.idc uid 0
set_inode_field Vendor_0002_Product_000e.idc gid 0
set_inode_field Vendor_0002_Product_000e.idc mode 0100644
ea_set Vendor_0002_Product_000e.idc security.selinux u:object_r:vendor_idc_file:s0\000
cd /system/system_ext/priv-app/PcInstaller
rm PcInstaller.apk
write $WORK_DIR/apk-work/patched.apk PcInstaller.apk
set_inode_field PcInstaller.apk uid 0
set_inode_field PcInstaller.apk gid 0
set_inode_field PcInstaller.apk mode 0100644
ea_set PcInstaller.apk security.selinux u:object_r:system_file:s0\000
DEBUGFS_EOF

SYS_SIZE=$(stat -c%s "$WORK_DIR/system.img")
if [ $((SYS_SIZE % 262144)) -eq 0 ]; then
  truncate -s +4K "$WORK_DIR/system.img"
  resize2fs "$WORK_DIR/system.img"
fi
e2fsck -fy "$WORK_DIR/system.img" || true

echo "[6/7] Generando ISO final y paquete OTA oficial (.tar)..."
xorriso -indev "$WORK_DIR/remastered-kernel.iso" \
  -outdev "$WORK_DIR/dist/lineage-pc-microg-ideapad100s.iso" \
  -boot_image any replay \
  -update "$WORK_DIR/system.img" /lineage/system.img

if [ -n "${PC_SECUREBOOT_KEY_B64:-}" ]; then
  echo "$PC_SECUREBOOT_KEY_B64" | base64 -d > "$WORK_DIR/keys/pc-secureboot.key"
  cp keys/ENROLL_THIS_KEY_IN_MOKMANAGER.der "$WORK_DIR/keys/ENROLL_THIS_KEY_IN_MOKMANAGER.der"
  VERSION_STAMP=$(echo "$RELEASE_TAG" | grep -oE '[0-9]{8}-[0-9]{4}' || date +%Y%m%d-%H%M)
  OTA_TAR="$WORK_DIR/dist/lineage-pc-update-${VERSION_STAMP}-microg.tar"
  PC_SECUREBOOT_KEYS="$WORK_DIR/keys" python3 "$WORK_DIR/device_pc/iso/make_update.py" update \
    "$OTA_TAR" \
    --system "$WORK_DIR/system.img" \
    --flavor microg \
    --kernel "$WORK_DIR/kernel-out/bzImage" \
    --version "$VERSION_STAMP"
fi

echo "[7/7] Generando checksums..."
sha256sum "$WORK_DIR/dist/"* > "$WORK_DIR/dist/SHA256SUMS.txt"

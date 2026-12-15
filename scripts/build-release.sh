#!/usr/bin/env bash
set -euo pipefail

BASE_ISO_URL="${1:?Falta URL de la ISO base de lineage-pc-microg}"
WORK_DIR="$(pwd)/work"
mkdir -p "$WORK_DIR/out-kernel" "$WORK_DIR/dist"

echo "[1/6] Clonando kernel y aplicando parches IdeaPad 100S..."
BASE_COMMIT=$(tr -d '[:space:]' < patches/kernel/BASE_COMMIT)
git init "$WORK_DIR/kernel-pc"
git -C "$WORK_DIR/kernel-pc" remote add origin https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
git -C "$WORK_DIR/kernel-pc" fetch --depth 1 origin "$BASE_COMMIT"
git -C "$WORK_DIR/kernel-pc" checkout FETCH_HEAD
git -C "$WORK_DIR/kernel-pc" apply "$(pwd)/patches/kernel/0001-ideapad100s-surface-bore.patch"
cp patches/kernel/ideapad100s_defconfig "$WORK_DIR/out-kernel/.config"

echo "[2/6] Compilando bzImage y módulos..."
make -C "$WORK_DIR/kernel-pc" O="$WORK_DIR/out-kernel" olddefconfig
make -C "$WORK_DIR/kernel-pc" O="$WORK_DIR/out-kernel" -j"$(nproc)" bzImage modules
make -C "$WORK_DIR/kernel-pc" O="$WORK_DIR/out-kernel" INSTALL_MOD_PATH="$WORK_DIR/modules-install" modules_install
MOD_REL_DIR=$(find "$WORK_DIR/modules-install/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n 1)

echo "[3/6] Descargando ISO base..."
curl -L "$BASE_ISO_URL" -o "$WORK_DIR/base.iso"

echo "[4/6] Remasterizando ISO con kernel y módulos personalizados..."
git clone --depth 1 https://github.com/mateusseiboth/android_device_pc_x86_64.git "$WORK_DIR/device_pc"
python3 "$WORK_DIR/device_pc/iso/remaster_iso.py" \
  "$WORK_DIR/base.iso" \
  "$WORK_DIR/remastered-kernel.iso" \
  --kernel "$WORK_DIR/out-kernel/arch/x86/boot/bzImage" \
  --modules "$MOD_REL_DIR" \
  --work "$WORK_DIR/iso-work"

echo "[5/6] Inyectando Vendor_0002_Product_000e.idc en /system/vendor/usr/idc/..."
xorriso -osirrox on -indev "$WORK_DIR/remastered-kernel.iso" \
  -extract /lineage/system.img "$WORK_DIR/system.img"

debugfs -w "$WORK_DIR/system.img" << DEBUGFS_EOF
cd /system/vendor/usr/idc
rm Vendor_0002_Product_000e.idc
write patches/device/Vendor_0002_Product_000e.idc Vendor_0002_Product_000e.idc
set_inode_field Vendor_0002_Product_000e.idc uid 0
set_inode_field Vendor_0002_Product_000e.idc gid 0
set_inode_field Vendor_0002_Product_000e.idc mode 0100644
ea_set Vendor_0002_Product_000e.idc security.selinux u:object_r:vendor_idc_file:s0\000
DEBUGFS_EOF

e2fsck -fy "$WORK_DIR/system.img" || true

xorriso -indev "$WORK_DIR/remastered-kernel.iso" \
  -outdev "$WORK_DIR/dist/lineage-pc-microg-ideapad100s.iso" \
  -boot_image any replay \
  -update "$WORK_DIR/system.img" /lineage/system.img

echo "[6/6] Extrayendo artefactos OTA ligeros (kernel + system.img)..."
xorriso -osirrox on -indev "$WORK_DIR/dist/lineage-pc-microg-ideapad100s.iso" \
  -extract /lineage/kernel "$WORK_DIR/dist/kernel" \
  -extract /lineage/system.img "$WORK_DIR/dist/system.img"

sha256sum "$WORK_DIR/dist/kernel" "$WORK_DIR/dist/system.img" > "$WORK_DIR/dist/SHA256SUMS.txt"

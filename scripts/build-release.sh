#!/usr/bin/env bash
set -euo pipefail

BASE_ISO_URL="${1:?Falta URL de la ISO base de lineage-pc-microg}"
RELEASE_TAG="${2:-$(date +%Y%m%d-%H%M)}"
BUILD_STAGE="${BUILD_STAGE:-all}"
WORK_DIR="$(pwd)/work"
mkdir -p "$WORK_DIR/kernel-out" "$WORK_DIR/dist" "$WORK_DIR/keys" "$WORK_DIR/apk-work" "$WORK_DIR/sys-mnt"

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
      openssl x509 -inform DER -in keys/ENROLL_THIS_KEY_IN_MOKMANAGER.der -out "$WORK_DIR/keys/pc-secureboot.pem"
      cat "$WORK_DIR/keys/pc-secureboot.key" "$WORK_DIR/keys/pc-secureboot.pem" > "$WORK_DIR/keys/pc-secureboot-kernel.pem"
      sed -i "s|^CONFIG_MODULE_SIG_KEY=.*|CONFIG_MODULE_SIG_KEY=\"$WORK_DIR/keys/pc-secureboot-kernel.pem\"|" "$WORK_DIR/out-kernel/.config"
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

echo "[Pre-flight] Clonando herramientas upstream y validando todo el pipeline antes de descargar la ISO..."
rm -rf "$WORK_DIR/device_pc" "$WORK_DIR/preflight"
git clone --depth 1 https://github.com/mateusseiboth/android_device_pc_x86_64.git "$WORK_DIR/device_pc"

for bin in xorriso mkfs.erofs apksigner sbsign sbverify depmod openssl zstd cpio cc; do
  command -v "$bin" >/dev/null || { echo "Falta binario requerido: $bin"; exit 1; }
done

# Parchear read_props en make_update.py para leer build.prop desde archivo en sistemas EROFS (sin debugfs)
python3 - "$WORK_DIR/device_pc/iso/make_update.py" << 'PATCH_PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = "    out = subprocess.run(['debugfs', '-R', 'cat /system/build.prop', str(image)], capture_output=True,\n                         text=True).stdout"
new = (
    "    if os.environ.get('CAPIVA_BUILD_PROP'):\n"
    "        out = Path(os.environ['CAPIVA_BUILD_PROP']).read_text(encoding='utf-8')\n"
    "    else:\n"
    "        out = subprocess.run(['debugfs', '-R', 'cat /system/build.prop', str(image)], capture_output=True,\n"
    "                             text=True).stdout"
)
assert old in s, "No se encontró read_props en make_update.py"
s = s.replace(old, new, 1)

old_initrd = """def add_initrd(work):
    scratch = work / 'initrd-work'
    scratch.mkdir()
    build_initrd(work / 'initrd.img', scratch)
    shutil.rmtree(scratch)
    return {'name': 'initrd.img', 'role': 'initrd', **describe(work / 'initrd.img')}"""
new_initrd = """def add_initrd(work):
    if os.environ.get('CAPIVA_INITRD_IMG'):
        shutil.copy(os.environ['CAPIVA_INITRD_IMG'], work / 'initrd.img')
        return {'name': 'initrd.img', 'role': 'initrd', **describe(work / 'initrd.img')}
    scratch = work / 'initrd-work'
    scratch.mkdir()
    build_initrd(work / 'initrd.img', scratch)
    shutil.rmtree(scratch)
    return {'name': 'initrd.img', 'role': 'initrd', **describe(work / 'initrd.img')}"""
assert old_initrd in s, "No se encontró add_initrd en make_update.py"
p.write_text(s.replace(old_initrd, new_initrd, 1), encoding="utf-8")
PATCH_PY

if [ -n "${PC_SECUREBOOT_KEY_B64:-}" ]; then
  echo "$PC_SECUREBOOT_KEY_B64" | base64 -d > "$WORK_DIR/keys/pc-secureboot.key"
  cp keys/ENROLL_THIS_KEY_IN_MOKMANAGER.der "$WORK_DIR/keys/pc-secureboot.der"
  openssl x509 -inform DER -in "$WORK_DIR/keys/pc-secureboot.der" -out "$WORK_DIR/keys/pc-secureboot.crt"
  cat "$WORK_DIR/keys/pc-secureboot.key" "$WORK_DIR/keys/pc-secureboot.crt" > "$WORK_DIR/keys/pc-secureboot.pem"
fi

mkdir -p "$WORK_DIR/preflight"
apksigner --version >/dev/null && echo "[Pre-flight] apksigner OK"
mkdir -p "$WORK_DIR/preflight/erofs-dir" && printf "ok\n" > "$WORK_DIR/preflight/erofs-dir/f"
if mkfs.erofs -zzstd,9 "$WORK_DIR/preflight/erofs-test.img" "$WORK_DIR/preflight/erofs-dir" >/dev/null 2>&1; then
  EROFS_COMP="-zzstd,9"
else
  rm -f "$WORK_DIR/preflight/erofs-test.img"
  mkfs.erofs -zlzma,6 "$WORK_DIR/preflight/erofs-test.img" "$WORK_DIR/preflight/erofs-dir" >/dev/null
  EROFS_COMP="-zlzma,6"
fi
echo "[Pre-flight] mkfs.erofs $EROFS_COMP OK"
if [ -n "${PC_SECUREBOOT_KEY_B64:-}" ]; then
  printf 'ro.system.build.date.utc=1700000000\nro.system.build.fingerprint=capiva/preflight\n' > "$WORK_DIR/preflight/build.prop"
  printf 'dummy-initrd\n' > "$WORK_DIR/preflight/initrd.img"
  truncate -s 266240 "$WORK_DIR/preflight/system.img"
  CAPIVA_BUILD_PROP="$WORK_DIR/preflight/build.prop" \
  CAPIVA_INITRD_IMG="$WORK_DIR/preflight/initrd.img" \
  PC_SECUREBOOT_KEYS="$WORK_DIR/keys" \
    python3 "$WORK_DIR/device_pc/iso/make_update.py" update \
      "$WORK_DIR/preflight/test-ota.tar" \
      --system "$WORK_DIR/preflight/system.img" \
      --flavor microg \
      --kernel "$WORK_DIR/kernel-out/bzImage" \
      --version "20261216-0000"
  tar -tf "$WORK_DIR/preflight/test-ota.tar"
  echo "[Pre-flight] make_update.py end-to-end (sbsign/sbverify/zstd/openssl/tar) OK"
fi
rm -rf "$WORK_DIR/preflight"

echo "[3/7] Descargando ISO base..."
df -h "$WORK_DIR"
curl -L "$BASE_ISO_URL" -o "$WORK_DIR/base.iso"

echo "[4/7] Extrayendo system.img (EROFS)..."
xorriso -osirrox on -indev "$WORK_DIR/base.iso" \
  -extract /lineage/system.img "$WORK_DIR/system.img" \
  -extract /lineage/initrd.img "$WORK_DIR/initrd.img"

sudo mount -t erofs -o loop,ro "$WORK_DIR/system.img" "$WORK_DIR/sys-mnt"
sudo rm -rf "$WORK_DIR/sys-root"
sudo mkdir -p "$WORK_DIR/sys-root"
sudo cp -a --preserve=all "$WORK_DIR/sys-mnt/." "$WORK_DIR/sys-root/"
sudo umount "$WORK_DIR/sys-mnt"
rm -f "$WORK_DIR/system.img"

echo "[5/7] Parcheando PcInstaller.apk, inyectando módulos del kernel y Vendor_0002_Product_000e.idc..."
sudo cp "$WORK_DIR/sys-root/system/build.prop" "$WORK_DIR/build.prop"
sudo cp "$WORK_DIR/sys-root/system/system_ext/priv-app/PcInstaller/PcInstaller.apk" "$WORK_DIR/apk-work/orig.apk"
sudo chown "$(id -u):$(id -g)" "$WORK_DIR/build.prop" "$WORK_DIR/apk-work/orig.apk"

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

APKSIGNER=$(command -v apksigner)
"$APKSIGNER" sign --key "$WORK_DIR/apk-work/platform.pk8" --cert "$WORK_DIR/apk-work/platform.x509.pem" \
  --out "$WORK_DIR/apk-work/patched.apk" "$WORK_DIR/apk-work/unsigned.apk"

sudo python3 - "$WORK_DIR" "$MOD_REL_DIR" "$(pwd)/patches/device/Vendor_0002_Product_000e.idc" << 'EROFS_PY'
import os, sys, shutil
from pathlib import Path

work = Path(sys.argv[1])
mod_rel_dir = Path(sys.argv[2])
idc_src = Path(sys.argv[3])
sys_root = work / "sys-root"

sys.path.insert(0, str(work / "device_pc/iso"))
import remaster_iso

def install_file(src: Path, dst: Path, selinux_label: str, mode: int = 0o644):
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() or dst.is_symlink():
        dst.unlink()
    shutil.copy2(src, dst)
    os.chown(dst, 0, 0)
    os.chmod(dst, mode)
    os.setxattr(dst, b"security.selinux", selinux_label.encode() + b"\x00")

# 1. Reemplazar módulos del kernel y generar índices (modules.dep/alias/softdep/load)
mod_dst = sys_root / "system/vendor/lib/modules"
official_load = (mod_dst / "modules.load").read_text().split()
modules = remaster_iso.flat_modules(mod_rel_dir)
idx_work = work / "mod-indexes"
idx_work.mkdir(parents=True, exist_ok=True)
indexes = remaster_iso.make_indexes(modules, official_load, idx_work)

for f in list(mod_dst.iterdir()):
    if f.is_file() or f.is_symlink():
        f.unlink()

for name, src in list(modules.items()) + list(indexes.items()):
    install_file(src, mod_dst / name, "u:object_r:vendor_file:s0")

# 2. Inyectar Vendor_0002_Product_000e.idc
install_file(
    idc_src,
    sys_root / "system/vendor/usr/idc/Vendor_0002_Product_000e.idc",
    "u:object_r:vendor_idc_file:s0",
)

# 3. Inyectar PcInstaller.apk parcheado y firmado
install_file(
    work / "apk-work/patched.apk",
    sys_root / "system/system_ext/priv-app/PcInstaller/PcInstaller.apk",
    "u:object_r:system_file:s0",
)
print(f"Inyectados {len(modules)} módulos, IDC y PcInstaller.apk en sys-root.")
EROFS_PY

echo "[6/7] Reempaquetando system.img (EROFS), ISO final y paquete OTA oficial (.tar)..."
sudo mkfs.erofs "$EROFS_COMP" "$WORK_DIR/system.img" "$WORK_DIR/sys-root"
sudo chown "$(id -u):$(id -g)" "$WORK_DIR/system.img"
sudo rm -rf "$WORK_DIR/sys-root"

# Evitar múltiplo exacto de 256 KiB (requisito de make_update.py / pc-installd)
SYS_SIZE=$(stat -c%s "$WORK_DIR/system.img")
if [ $((SYS_SIZE % 262144)) -eq 0 ]; then
  truncate -s +4K "$WORK_DIR/system.img"
  echo "system.img ajustado (+4K) para evitar múltiplo de 256 KiB."
fi

ISO_KERNEL="$WORK_DIR/kernel-out/bzImage"
if [ -n "${PC_SECUREBOOT_KEY_B64:-}" ]; then
  sbsign --key "$WORK_DIR/keys/pc-secureboot.key" --cert "$WORK_DIR/keys/pc-secureboot.crt" \
    --output "$WORK_DIR/kernel-signed" "$WORK_DIR/kernel-out/bzImage"
  ISO_KERNEL="$WORK_DIR/kernel-signed"
fi

ISO_OUT="$WORK_DIR/dist/lineage-pc-microg-ideapad100s.iso"
xorriso -indev "$WORK_DIR/base.iso" \
  -outdev "$ISO_OUT" \
  -boot_image any replay \
  -update "$ISO_KERNEL" /lineage/kernel \
  -update "$WORK_DIR/system.img" /lineage/system.img
rm -f "$WORK_DIR/base.iso"

# GitHub Releases limita cada archivo a 2 GiB (2,147,483,648 bytes)
ISO_SIZE=$(stat -c%s "$ISO_OUT")
if [ "$ISO_SIZE" -gt 2000000000 ]; then
  echo "ISO de $((ISO_SIZE >> 20)) MiB supera el límite de GitHub Releases; dividiendo en partes de 1900 MiB..."
  split -b 1900M "$ISO_OUT" "${ISO_OUT}.part"
  rm -f "$ISO_OUT"
fi

if [ -n "${PC_SECUREBOOT_KEY_B64:-}" ]; then
  VERSION_STAMP=$(echo "$RELEASE_TAG" | grep -oE '[0-9]{8}-[0-9]{4}' || date +%Y%m%d-%H%M)
  OTA_TAR="$WORK_DIR/dist/lineage-pc-update-${VERSION_STAMP}-microg.tar"
  CAPIVA_BUILD_PROP="$WORK_DIR/build.prop" CAPIVA_INITRD_IMG="$WORK_DIR/initrd.img" PC_SECUREBOOT_KEYS="$WORK_DIR/keys" \
    python3 "$WORK_DIR/device_pc/iso/make_update.py" update \
    "$OTA_TAR" \
    --system "$WORK_DIR/system.img" \
    --flavor microg \
    --kernel "$WORK_DIR/kernel-out/bzImage" \
    --version "$VERSION_STAMP"
  TAR_SIZE=$(stat -c%s "$OTA_TAR")
  echo "Paquete OTA generado: $OTA_TAR ($((TAR_SIZE >> 20)) MiB)"
  if [ "$TAR_SIZE" -ge 2147483648 ]; then
    echo "ADVERTENCIA: El .tar OTA ($TAR_SIZE bytes) supera el límite de 2 GiB de GitHub Releases."
  fi
fi

echo "[7/7] Generando checksums..."
(cd "$WORK_DIR/dist" && sha256sum * > SHA256SUMS.txt)

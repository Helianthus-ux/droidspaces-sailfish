#!/usr/bin/env python3
"""Replace the kernel payload of an Android boot image, keeping its ramdisk.

Used to hand KitsuneMask a clean base (stock ramdisk + freshly built kernel):
patching an already-patched image twice produces an unbootable ramdisk.

usage: repack_boot.py <base-boot.img> <Image.lz4-dtb> <out-boot.img>
"""
import hashlib
import struct
import sys

BOOT_MAGIC = b"ANDROID!"


def main() -> int:
    if len(sys.argv) != 4:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2

    base_path, kernel_path, out_path = sys.argv[1:4]
    base = open(base_path, "rb").read()
    kernel = open(kernel_path, "rb").read()

    if base[:8] != BOOT_MAGIC:
        print(f"{base_path}: not an Android boot image", file=sys.stderr)
        return 1

    (k_size, _k_addr, r_size, _r_addr,
     s_size, _s_addr, _tags_addr, page) = struct.unpack("<8I", base[8:40])
    hdr_version = struct.unpack("<I", base[40:44])[0]
    if page not in (2048, 4096, 8192, 16384):
        print(f"unexpected page size {page}", file=sys.stderr)
        return 1

    def pages(n: int) -> int:
        return (n + page - 1) // page * page

    ramdisk_off = page + pages(k_size)
    ramdisk = base[ramdisk_off:ramdisk_off + r_size]
    if len(ramdisk) != r_size:
        print("ramdisk truncated", file=sys.stderr)
        return 1
    # Anything after the ramdisk (second stage / appended dtb) is preserved as-is.
    tail = base[ramdisk_off + pages(r_size):]

    header = bytearray(base[:page])
    struct.pack_into("<I", header, 8, len(kernel))

    image = bytes(header) + kernel + b"\x00" * (pages(len(kernel)) - len(kernel))
    image += ramdisk + b"\x00" * (pages(r_size) - r_size)
    image += tail

    # id = SHA1(kernel, kernel_size, ramdisk, ramdisk_size, second, second_size,
    #           dt, dt_size) — written at offset 576, exactly 20 bytes.
    if hdr_version >= 1:
        digest = hashlib.sha1()
        digest.update(kernel)
        digest.update(struct.pack("<I", len(kernel)))
        digest.update(ramdisk)
        digest.update(struct.pack("<I", r_size))
        digest.update(b"")
        digest.update(struct.pack("<I", 0))
        digest.update(b"")
        digest.update(struct.pack("<I", 0))
        header[576:596] = digest.digest()

    if len(image) < len(base):
        image += b"\x00" * (len(base) - len(image))

    open(out_path, "wb").write(image)
    print(f"{out_path}: kernel={len(kernel)} ramdisk={r_size} total={len(image)}")
    print(f"kernel md5: {hashlib.md5(kernel).hexdigest()}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

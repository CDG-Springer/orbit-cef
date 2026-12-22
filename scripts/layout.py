#!/usr/bin/env python3
"""Turns CEF's minimal distribution into the folder cef-dll-sys takes as CEF_PATH.

    layout.py <cef_binary_..._minimal.tar.bz2> <patches folder> <out.tar.bz2>
    layout.py --test

The crate looks for <CEF_PATH>/<version>/cef_windows_x86_64, with Release and
Resources merged at its top and an archive.json that names the version. This
does what its download step (download-cef's extract_target_archive) does, and
keeps CEF's licence. The new archive unpacks straight into CEF_PATH.
"""

import hashlib
import io
import json
import pathlib
import re
import sys
import tarfile
import tempfile

MERGED = ("Release", "Resources")
KEPT = ("CMakeLists.txt", "cmake", "include", "libcef_dll", "CREDITS.html", "LICENSE.txt")
REQUIRED = (
    "libcef.dll", "libcef.lib", "chrome_elf.dll", "bootstrap.exe", "bootstrapc.exe",
    "icudtl.dat", "resources.pak", "v8_context_snapshot.bin", "locales/en-US.pak",
    "CMakeLists.txt", "cmake/cef_variables.cmake", "include/cef_api_versions.h",
    "include/cef_version.h", "libcef_dll/CMakeLists.txt", "CREDITS.html", "LICENSE.txt",
)
# What the patches add to libcef.dll. They are found by name at run time.
EXPORTS = (
    "bark_passwords_set_handler", "bark_passwords_answer",
    "orbit_media_can_float", "orbit_media_float", "orbit_media_unfloat",
)


def new_name(path):
    """Where a file of the distribution goes, or None to leave it out."""
    top, _, rest = path.partition("/")
    if top in MERGED:
        return rest or None
    return path if top in KEPT else None


def convert(archive, patches, out, exports=EXPORTS):
    name = archive.name.removesuffix(".tar.bz2")
    match = re.fullmatch(r"cef_binary_([\d.]+)\+.+_windows64_minimal", name)
    if not match:
        sys.exit(f"{archive.name} is not a minimal windows64 distribution")
    version = match[1]
    top = f"{version}/cef_windows_x86_64"
    seen = set()

    with tarfile.open(archive, "r:bz2") as source, tarfile.open(out, "w:bz2") as target:
        def add(path, data):
            info = tarfile.TarInfo(f"{top}/{path}")
            info.size = len(data)
            target.addfile(info, io.BytesIO(data))

        for member in source:
            if member.isdir():
                continue
            path = new_name(member.name.partition("/")[2])
            if path is None:
                continue
            if not member.isfile() or path in seen:
                sys.exit(f"unexpected entry {member.name}")
            seen.add(path)
            data = source.extractfile(member).read()
            if path == "libcef.dll":
                missing = [e for e in exports if b"\0%s\0" % e.encode() not in data]
                if missing:
                    sys.exit(f"libcef.dll does not export {', '.join(missing)}")
            info = tarfile.TarInfo(f"{top}/{path}")
            info.size, info.mtime, info.mode = len(data), member.mtime, member.mode
            target.addfile(info, io.BytesIO(data))

        absent = [path for path in REQUIRED if path not in seen]
        if absent:
            sys.exit(f"the distribution lacks {', '.join(absent)}")
        with archive.open("rb") as file:
            sha1 = hashlib.file_digest(file, "sha1").hexdigest()
        add("archive.json", json.dumps(
            {"type": "minimal", "name": archive.name, "sha1": sha1}, indent=2).encode())
        add("orbit-cef-build.json", json.dumps({
            "cef_version": version,
            "cef_build": name.removeprefix("cef_binary_").removesuffix("_windows64_minimal"),
            "proprietary_codecs": True,
            "ffmpeg_branding": "Chrome",
            "patches": sorted(patch.name for patch in patches.glob("*.patch")),
        }, indent=2).encode())
    print(f"{out.name}: {len(seen)} files of {name}")


def test():
    with tempfile.TemporaryDirectory() as folder:
        folder = pathlib.Path(folder)
        name = "cef_binary_1.2.3+gabc+chromium-1.0.0.0_windows64_minimal"
        archive, out = folder / f"{name}.tar.bz2", folder / "out.tar.bz2"
        dll = b"MZ\0" + b"\0".join(e.encode() for e in EXPORTS) + b"\0"

        def write(dll):
            files = {("Resources/" if p.endswith((".pak", ".dat")) else
                      "" if new_name(p) else "Release/") + p: b"x" for p in REQUIRED}
            files.update({"Release/libcef.dll": dll, "README.txt": b"x"})
            with tarfile.open(archive, "w:bz2") as tar:
                for path, data in files.items():
                    info = tarfile.TarInfo(f"{name}/{path}")
                    info.size = len(data)
                    tar.addfile(info, io.BytesIO(data))

        write(dll)
        convert(archive, folder, out)
        with tarfile.open(out) as tar:
            names = set(tar.getnames())
        top = "1.2.3/cef_windows_x86_64/"
        extra = ("archive.json", "orbit-cef-build.json")
        assert names == {top + path for path in REQUIRED + extra}, names

        write(dll.replace(b"orbit_media_float", b"orbit_media_xxxxx"))
        try:
            convert(archive, folder, out)
        except SystemExit as error:
            assert "orbit_media_float" in str(error)
        else:
            raise AssertionError("a missing export went unnoticed")
    print("ok")


if __name__ == "__main__":
    if sys.argv[1:] == ["--test"]:
        test()
    elif len(sys.argv) == 4:
        convert(*map(pathlib.Path, sys.argv[1:]))
    else:
        sys.exit(__doc__)

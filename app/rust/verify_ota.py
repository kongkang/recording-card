"""Check OTA bindings in built release libraries, APKs, App Bundles and IPAs."""
import argparse
from pathlib import Path
from zipfile import ZipFile

REQUIRED = (
    b"https://block2-api.wainao.chat/api",
    b"/ota/info?mod=main",
    b"/ota/info?mod=wifi",
    b"https://hdd.dev.reai.com/ota/dyj2/",
)
FORBIDDEN = (b"dyj2.dev.reai.com", b"120.76.205.34")


def verify(name, data):
    if any(value not in data for value in REQUIRED) or any(value in data for value in FORBIDDEN):
        raise SystemExit(f"{name}: OTA source mismatch, rebuild the Rust bridge before packaging")
    print(f"PASS {name}: main and wifi use primary OTA")


def verify_app(name, data):
    primary = b"https://hdd.dev.reai.com/api/ota/info?mod=app"
    if primary not in data or any(v in data for v in FORBIDDEN):
        raise SystemExit(f"{name}: incorrect first-generation OTA source")
    print(f"PASS {name}: primary first-generation OTA")


def check(path):
    if path.is_dir():
        files = sorted(path.glob("*/libcard_bridge.so"))
        if not files:
            raise SystemExit(f"{path}: missing libcard_bridge.so")
        for file in files:
            check(file)
    elif path.suffix == ".ipa":
        with ZipFile(path) as bundle:
            verify("Runner", bundle.read("Payload/Runner.app/Runner"))
            verify_app("App.framework", bundle.read("Payload/Runner.app/Frameworks/App.framework/App"))
    elif path.suffix in (".aab", ".apk"):
        prefix = "base/lib/" if path.suffix == ".aab" else "lib/"
        with ZipFile(path) as bundle:
            libs = [item for item in bundle.infolist()
                    if item.filename.startswith(prefix) and item.filename.endswith("/libcard_bridge.so")]
            if not libs:
                raise SystemExit(f"{path}: missing libcard_bridge.so")
            for lib in libs:
                verify(lib.filename, bundle.read(lib))
            apps = [name for name in bundle.namelist()
                    if name.startswith(prefix) and name.endswith("/libapp.so")]
            if not apps:
                raise SystemExit(f"{path}: missing Flutter application library")
            for name in apps:
                verify_app(name, bundle.read(name))
    else:
        verify(path.name, path.read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("inputs", nargs="+", type=Path)
    for item in parser.parse_args().inputs:
        check(item)

"""Verify the disk image and launch the packaged app on the runner's native CPU."""

import platform
import plistlib
from pathlib import Path
import subprocess
import sys
import tempfile


WINDOW_CHECK = r"""
import CoreGraphics
import Foundation

let pid = Int(CommandLine.arguments.last!)!
let deadline = Date().addingTimeInterval(20)
while Date() < deadline {
  let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                           kCGNullWindowID) as? [[String: Any]] ?? []
  if windows.contains(where: { ($0[kCGWindowOwnerPID as String] as? Int) == pid &&
                              ($0[kCGWindowLayer as String] as? Int) == 0 }) {
    exit(0)
  }
  usleep(300_000)
}
fputs("The release app did not open a window.\n", stderr)
exit(1)
"""


def run(*args):
    subprocess.run(args, check=True, timeout=90)


def smoke(image: Path):
    subprocess.run(
        ["shasum", "-a", "256", "-c", image.name + ".sha256"],
        cwd=image.parent,
        check=True,
        timeout=60,
    )
    run("hdiutil", "verify", "-quiet", str(image))
    with tempfile.TemporaryDirectory(prefix="agents-macos-smoke-") as root:
        mount = Path(root, "mounted")
        mount.mkdir()
        run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", str(mount), str(image))
        try:
            assert (mount / "Applications").readlink() == Path("/Applications")
            copied = Path(root, "Agents.app")
            run("ditto", str(mount / "Agents.app"), str(copied))
        finally:
            run("hdiutil", "detach", "-quiet", str(mount))
        run("codesign", "--verify", "--deep", "--strict", str(copied))
        with (copied / "Contents/Info.plist").open("rb") as plist:
            info = plistlib.load(plist)
        assert image.name == f"agents-{info['CFBundleShortVersionString']}-macos-universal.dmg"
        exe = copied / "Contents/MacOS" / info["CFBundleExecutable"]
        run("lipo", str(exe), "-verify_arch", "arm64", "x86_64")
        with (Path(root) / "app.log").open("w+") as log:
            proc = subprocess.Popen([str(exe), "--demo"], stdout=log, stderr=subprocess.STDOUT)
            try:
                run("swift", "-e", WINDOW_CHECK, str(proc.pid))
                assert proc.poll() is None, f"App exited with {proc.returncode}"
            except (subprocess.SubprocessError, AssertionError):
                log.seek(0)
                print(log.read()[-6000:], file=sys.stderr)
                raise
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)
        print(f"Agents {info['CFBundleShortVersionString']} launched on {platform.machine()}.")
        print(f"Minimum macOS: {info['LSMinimumSystemVersion']}")


if __name__ == "__main__":
    smoke(Path(sys.argv[1]).resolve(strict=True))

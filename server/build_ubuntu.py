"""Build a self-contained amd64 AgentsHost package on Ubuntu 24.04."""

import hashlib
import os
import platform
import shutil
import subprocess
import tempfile
from pathlib import Path

from build_backend import HERE, ROOT, VERSION, host_command, notices
from export_api import export


def main():
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("Build the Ubuntu host on a Linux x86-64 machine.")
    export(check=True)
    dist = ROOT / "dist"
    dist.mkdir(exist_ok=True)
    name = f"agents-host_{VERSION}_amd64.deb"
    with tempfile.TemporaryDirectory(prefix="agents-host-build-") as tmp:
        work = Path(tmp)
        subprocess.run(host_command(work), cwd=work, check=True)
        root = work / "package"
        library = root / "usr/lib/agents-host"
        library.parent.mkdir(parents=True)
        shutil.move(work / "host/AgentsHost", library)
        docs = root / "usr/share/doc/agents-host"
        docs.mkdir(parents=True)
        notices(docs / "licenses")
        shutil.copyfile(ROOT / "LICENSE", docs / "copyright")
        shutil.copyfile(HERE / "README.md", docs / "README.md")
        binary = root / "usr/bin/agents-host"
        binary.parent.mkdir(parents=True)
        binary.symlink_to("../lib/agents-host/AgentsHost")
        unit = root / "usr/lib/systemd/user/agents-host.service"
        unit.parent.mkdir(parents=True)
        shutil.copyfile(HERE / "installer" / unit.name, unit)
        control = root / "DEBIAN/control"
        control.parent.mkdir()
        control.write_text(
            f"Package: agents-host\nVersion: {VERSION}\nArchitecture: amd64\n"
            "Maintainer: Agents maintainers <noreply@github.com>\n"
            "Section: devel\nPriority: optional\n"
            "Depends: libc6 (>= 2.39), libstdc++6, zlib1g, ca-certificates, git\n"
            "Description: Agents roundtable host for Ubuntu\n"
            " Local project service, device pairing and native agent runtimes.\n",
            encoding="utf-8",
        )
        with tempfile.TemporaryDirectory(dir=dist) as stage:
            deb = Path(stage) / name
            subprocess.run(["dpkg-deb", "--root-owner-group", "-Zxz", "-z3", "--build", root, deb], check=True)
            with deb.open("rb") as stream:
                checksum = hashlib.file_digest(stream, "sha256").hexdigest()
            sidecar = deb.with_name(deb.name + ".sha256")
            sidecar.write_text(f"{checksum}  {name}\n", encoding="ascii")
            os.replace(deb, dist / name)
            os.replace(sidecar, dist / sidecar.name)
    print(dist / name)


if __name__ == "__main__":
    main()

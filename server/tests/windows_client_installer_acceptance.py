"""Exercise the desktop MSI on a disposable Windows runner with no installed client."""

import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile

from installer import client_msi
from windows_installer_acceptance import check_wizard, products, registry


def validate(package, work):
    version = package.name.removeprefix("agents-client-").removesuffix("-windows-x64.msi")
    with package.open("rb") as source:
        expected = package.with_suffix(".msi.sha256").read_text(encoding="ascii").split()[0]
        assert hashlib.file_digest(source, "sha256").hexdigest() == expected
    check_wizard(package)
    if products(client_msi.UPGRADE_CODE) or registry(client_msi.CLIENT_KEY, "InstallLocation"):
        raise SystemExit("Use a clean account without an installed Agents client.")
    app = work / "Client Files"
    menu = work / "Start Menu"
    older = work / "older"
    older.mkdir()
    (older / "agents_client.exe").write_bytes(b"test fixture")
    (older / "obsolete.txt").write_bytes(b"obsolete")
    previous = work / "old.msi"
    client_msi.build(older, previous, "0.0.1")

    def install(action, path, expected=0):
        command = subprocess.list2cmdline(["msiexec", action, path, "/qn", "/norestart"])
        result = subprocess.run(command + f' INSTALLFOLDER="{app}" CLIENTMENU="{menu}"', timeout=120)
        assert result.returncode == expected, (action, path, result.returncode)

    try:
        install("/i", previous)
        assert (app / "obsolete.txt").is_file()
        install("/i", package)
        assert products(client_msi.UPGRADE_CODE) == {client_msi.guid("product/" + version)}
        assert not (app / "obsolete.txt").exists()
        assert (app / "agents_client.exe").stat().st_size > 1000
        assert (app / "data/app.so").is_file()
        assert not (app / "AgentsHost").exists()
        assert Path(registry(client_msi.CLIENT_KEY, "InstallLocation")) == app
        shortcut = menu / "Agents.lnk"
        assert shortcut.is_file()
        shortcut.unlink()
        install("/i", package)
        assert shortcut.is_file()
        install("/i", previous, expected=1603)
        install("/x", package)
        assert not products(client_msi.UPGRADE_CODE)
        assert not shortcut.exists() and not (app / "agents_client.exe").exists()
        print("Client MSI upgrade, repair, downgrade protection and uninstall passed.")
    finally:
        for value in products(client_msi.UPGRADE_CODE):
            install("/x", value)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="AgentsClientQA-") as tmp:
        validate(Path(sys.argv[1]).resolve(), Path(tmp).resolve())

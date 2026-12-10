"""Host-local protection for autocomplete provider credentials."""

import ctypes
import os
import secrets
import stat
import sys
import tempfile
from ctypes import wintypes
from pathlib import Path

from .file_store import ApiError


def unavailable():
    return ApiError(503, "autocomplete_key_store_unavailable", "无法使用主机的私有补全密钥存储")


class Blob(ctypes.Structure):
    _fields_ = [("size", wintypes.DWORD), ("data", ctypes.c_void_p)]


def dpapi(data, salt, *, decrypt=False, machine=False):
    crypt = ctypes.WinDLL("crypt32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    fn = crypt.CryptUnprotectData if decrypt else crypt.CryptProtectData
    ptr = ctypes.POINTER(Blob)
    fn.argtypes = [ptr, ctypes.c_void_p, ptr, ctypes.c_void_p, ctypes.c_void_p, wintypes.DWORD, ptr]
    fn.restype = wintypes.BOOL
    kernel.LocalFree.argtypes = [ctypes.c_void_p]
    kernel.LocalFree.restype = ctypes.c_void_p
    raw = ctypes.create_string_buffer(data)
    entropy = ctypes.create_string_buffer(salt)
    src = Blob(len(data), ctypes.addressof(raw))
    extra = Blob(len(salt), ctypes.addressof(entropy))
    out = Blob()
    try:
        if not fn(
            ctypes.byref(src),
            None,
            ctypes.byref(extra),
            None,
            None,
            1 | (4 if machine and not decrypt else 0),
            ctypes.byref(out),
        ):
            raise ctypes.WinError(ctypes.get_last_error())
        return ctypes.string_at(out.data, out.size)
    finally:
        ctypes.memset(raw, 0, len(data))
        if out.data:
            ctypes.memset(out.data, 0, out.size)
            kernel.LocalFree(out.data)


def private_file(path):
    """Create a new file with a protected DACL from the instant it exists."""
    import msvcrt

    adv = ctypes.WinDLL("advapi32", use_last_error=True)
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)

    class SecurityAttributes(ctypes.Structure):
        _fields_ = [("length", wintypes.DWORD), ("descriptor", ctypes.c_void_p), ("inherit", wintypes.BOOL)]

    convert = adv.ConvertStringSecurityDescriptorToSecurityDescriptorW
    convert.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p]
    create = kernel.CreateFileW
    create.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        ctypes.POINTER(SecurityAttributes),
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    create.restype = wintypes.HANDLE
    kernel.LocalFree.argtypes = [ctypes.c_void_p]
    kernel.LocalFree.restype = ctypes.c_void_p
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    descriptor = ctypes.c_void_p()
    # OWNER RIGHTS and LocalSystem only; no inherited access for other local users.
    if not convert("D:P(A;;FA;;;OW)(A;;FA;;;SY)", 1, ctypes.byref(descriptor), None):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        sa = SecurityAttributes(ctypes.sizeof(SecurityAttributes), descriptor, False)
        handle = create(str(path), 0x40000000, 0, ctypes.byref(sa), 1, 0x80, None)
        if handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            fd = msvcrt.open_osfhandle(handle, os.O_WRONLY | os.O_BINARY)
        except BaseException:
            kernel.CloseHandle(handle)
            raise
        return os.fdopen(fd, "wb")
    finally:
        kernel.LocalFree(descriptor)


class HostKeys:
    def __init__(self, folder):
        filename = "autocomplete.key" if sys.platform == "linux" else "autocomplete.entropy"
        self.path = Path(folder) / filename if folder is not None else None
        self.memory_salt = secrets.token_bytes(32) if folder is None else None

    def linux_key(self, create):
        if self.path is None:
            return self.memory_salt
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        try:
            fd = os.open(self.path, flags)
        except FileNotFoundError:
            if not create:
                raise
            with tempfile.NamedTemporaryFile(dir=self.path.parent, prefix=".autocomplete-") as temp:
                temp.write(secrets.token_bytes(32))
                temp.flush()
                os.fsync(temp.fileno())
                try:
                    os.link(temp.name, self.path)
                except FileExistsError:
                    pass
                else:
                    directory = os.open(self.path.parent, os.O_RDONLY | os.O_DIRECTORY)
                    try:
                        os.fsync(directory)
                    finally:
                        os.close(directory)
            fd = os.open(self.path, flags)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(stream.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or info.st_mode & 0o077 or info.st_size != 32):
                raise unavailable()
            return stream.read(32)

    def entropy(self, create):
        if self.path is None:
            return self.memory_salt
        try:
            info = self.path.lstat()
        except FileNotFoundError:
            if not create:
                raise
            tmp = self.path.with_name(".autocomplete-" + secrets.token_hex(12) + ".tmp")
            try:
                with private_file(tmp) as handle:
                    handle.write(secrets.token_bytes(32))
                    handle.flush()
                    os.fsync(handle.fileno())
                try:
                    os.rename(tmp, self.path)
                except FileExistsError:
                    pass
            finally:
                tmp.unlink(missing_ok=True)
            info = self.path.lstat()
        if (
            not stat.S_ISREG(info.st_mode)
            or getattr(info, "st_file_attributes", 0) & 0x400
            or info.st_size != 32
        ):
            raise unavailable()
        return self.path.read_bytes()

    def protect(self, key, provider):
        salt = ("AgentsHost/autocomplete/v1/" + provider).encode()
        if sys.platform == "linux":
            from cryptography.hazmat.primitives.ciphers.aead import AESGCM

            try:
                nonce = secrets.token_bytes(12)
                return b"L1" + nonce + AESGCM(self.linux_key(True)).encrypt(nonce, key.encode(), salt)
            except (OSError, ValueError):
                raise unavailable() from None
        if os.name != "nt":
            raise unavailable()
        try:
            try:
                return b"U1" + dpapi(key.encode(), salt)
            except OSError as exc:
                # A restricted/service logon may not have a CurrentUser master key/profile.
                if exc.winerror not in (2, 3, 1312, -2146893813, 0x8009000B):
                    raise
            return b"M1" + dpapi(key.encode(), salt + self.entropy(True), machine=True)
        except OSError:
            raise unavailable() from None

    def unprotect(self, blob, provider):
        salt = ("AgentsHost/autocomplete/v1/" + provider).encode()
        if sys.platform == "linux" and blob[:2] == b"L1":
            from cryptography.exceptions import InvalidTag
            from cryptography.hazmat.primitives.ciphers.aead import AESGCM

            try:
                return AESGCM(self.linux_key(False)).decrypt(blob[2:14], blob[14:], salt).decode()
            except (OSError, ValueError, InvalidTag):
                raise unavailable() from None
        if os.name != "nt" or blob[:2] not in (b"U1", b"M1"):
            raise unavailable()
        try:
            if blob[:2] == b"M1":
                salt += self.entropy(False)
            return dpapi(blob[2:], salt, decrypt=True).decode()
        except (OSError, UnicodeError):
            raise unavailable() from None

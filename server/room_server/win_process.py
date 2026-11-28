"""Windows job handles owned by AgentsHost only. Closing one releases its process tree."""

import ctypes
import os
from ctypes import wintypes


class OwnedJob:
    def __init__(self, pid):
        self.handle = None
        if os.name != "nt":
            return
        k = ctypes.WinDLL("kernel32", use_last_error=True)
        self.api = k
        k.CreateJobObjectW.argtypes = [ctypes.c_void_p, wintypes.LPCWSTR]
        k.CreateJobObjectW.restype = wintypes.HANDLE
        k.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
        k.OpenProcess.restype = wintypes.HANDLE
        k.SetInformationJobObject.argtypes = [wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p, wintypes.DWORD]
        k.AssignProcessToJobObject.argtypes = [wintypes.HANDLE, wintypes.HANDLE]
        k.CloseHandle.argtypes = [wintypes.HANDLE]

        class Limits(ctypes.Structure):
            _fields_ = [
                ("processTime", ctypes.c_int64),
                ("jobTime", ctypes.c_int64),
                ("flags", wintypes.DWORD),
                ("minWorking", ctypes.c_size_t),
                ("maxWorking", ctypes.c_size_t),
                ("active", wintypes.DWORD),
                ("affinity", ctypes.c_size_t),
                ("priority", wintypes.DWORD),
                ("schedule", wintypes.DWORD),
            ]

        class Extended(ctypes.Structure):
            _fields_ = [("basic", Limits), ("io", ctypes.c_uint64 * 6), ("memory", ctypes.c_size_t * 4)]

        limits = Extended()
        limits.basic.flags = 0x2000
        handle = k.CreateJobObjectW(None, None)
        if not handle:
            raise ctypes.WinError(ctypes.get_last_error())
        process = k.OpenProcess(0x0001 | 0x0100, False, pid)
        try:
            if (
                not process
                or not k.SetInformationJobObject(handle, 9, ctypes.byref(limits), ctypes.sizeof(limits))
                or not k.AssignProcessToJobObject(handle, process)
            ):
                raise ctypes.WinError(ctypes.get_last_error())
            self.handle = handle
        finally:
            if process:
                k.CloseHandle(process)
            if not self.handle:
                k.CloseHandle(handle)

    def close(self):
        if self.handle:
            self.api.CloseHandle(self.handle)
            self.handle = None


def logon_environment():
    kernel = ctypes.WinDLL("kernel32", use_last_error=True)
    advapi = ctypes.WinDLL("advapi32", use_last_error=True)
    userenv = ctypes.WinDLL("userenv", use_last_error=True)
    kernel.GetCurrentProcess.restype = wintypes.HANDLE
    kernel.CloseHandle.argtypes = [wintypes.HANDLE]
    advapi.OpenProcessToken.argtypes = [wintypes.HANDLE, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
    userenv.CreateEnvironmentBlock.argtypes = [
        ctypes.POINTER(ctypes.c_void_p),
        wintypes.HANDLE,
        wintypes.BOOL,
    ]
    userenv.DestroyEnvironmentBlock.argtypes = [ctypes.c_void_p]
    token = wintypes.HANDLE()
    if not advapi.OpenProcessToken(kernel.GetCurrentProcess(), 0x0008 | 0x0002, ctypes.byref(token)):
        raise ctypes.WinError(ctypes.get_last_error())
    block = ctypes.c_void_p()
    try:
        if not userenv.CreateEnvironmentBlock(ctypes.byref(block), token, False):
            raise ctypes.WinError(ctypes.get_last_error())
        env = {}
        cursor = block.value
        while value := ctypes.wstring_at(cursor):
            cursor += (len(value) + 1) * ctypes.sizeof(ctypes.c_wchar)
            if not value.startswith("="):
                key, val = value.split("=", 1)
                env[key] = val
        return env
    finally:
        if block.value:
            userenv.DestroyEnvironmentBlock(block)
        kernel.CloseHandle(token)

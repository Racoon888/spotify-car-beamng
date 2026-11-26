"""
Per-app audio capture on Windows 10 2004+ / 11 ("process loopback").

Records exactly what one program (and its child processes) is playing, wherever
it plays it: no virtual cable, no routing. Same API as Microsoft's
ApplicationLoopback sample: ActivateAudioInterfaceAsync on the virtual device
"VAD\\Process_Loopback" with AUDIOCLIENT_ACTIVATION_PARAMS.

    cap = ProcessCapture(pid)      # root pid of the app
    cap.start()
    frames = cap.read(timeout)     # float32 numpy (n, 2) at 44100 Hz, or None
    cap.stop()
"""
import ctypes
import threading
from ctypes import POINTER, Structure, byref, c_byte, c_int, c_longlong, c_uint, c_ulong, c_ulonglong, c_ushort, c_void_p, c_wchar_p, cast, sizeof
from ctypes import wintypes

import sys
# Same COM threading model as SoundCard (multithreaded); comtypes would otherwise
# try to switch the thread to single-threaded and fail.
sys.coinit_flags = 0
import comtypes
import numpy as np
from comtypes import COMMETHOD, GUID, HRESULT, IUnknown, COMObject

RATE, CHANNELS = 44100, 2


class IActivateAudioInterfaceAsyncOperation(IUnknown):
    _iid_ = GUID("{72A22D78-CDE4-431D-B8CC-843A71199B6D}")
    _methods_ = [COMMETHOD([], HRESULT, "GetActivateResult",
                           (["out"], POINTER(HRESULT), "activateResult"),
                           (["out"], POINTER(POINTER(IUnknown)), "activatedInterface"))]


class IActivateAudioInterfaceCompletionHandler(IUnknown):
    _iid_ = GUID("{41D949AB-9862-444A-80F6-C261334DA5EB}")
    _methods_ = [COMMETHOD([], HRESULT, "ActivateCompleted",
                           (["in"], POINTER(IActivateAudioInterfaceAsyncOperation), "op"))]


class IAgileObject(IUnknown):
    _iid_ = GUID("{94ea2b94-e9cc-49e0-c0ff-ee64ca8f5b90}")
    _methods_ = []


class WAVEFORMATEX(Structure):
    _fields_ = [("wFormatTag", c_ushort), ("nChannels", c_ushort), ("nSamplesPerSec", c_ulong),
                ("nAvgBytesPerSec", c_ulong), ("nBlockAlign", c_ushort), ("wBitsPerSample", c_ushort),
                ("cbSize", c_ushort)]


class IAudioClient(IUnknown):
    _iid_ = GUID("{1CB9AD4C-DBFA-4c32-B178-C2F568A703B2}")
    _methods_ = [
        COMMETHOD([], HRESULT, "Initialize", (["in"], c_int, "mode"), (["in"], c_ulong, "flags"),
                  (["in"], c_longlong, "dur"), (["in"], c_longlong, "per"),
                  (["in"], POINTER(WAVEFORMATEX), "fmt"), (["in"], c_void_p, "guid")),
        COMMETHOD([], HRESULT, "GetBufferSize", (["out"], POINTER(c_uint), "n")),
        COMMETHOD([], HRESULT, "GetStreamLatency", (["out"], POINTER(c_longlong), "l")),
        COMMETHOD([], HRESULT, "GetCurrentPadding", (["out"], POINTER(c_uint), "p")),
        COMMETHOD([], HRESULT, "IsFormatSupported", (["in"], c_int, "m"), (["in"], c_void_p, "f"),
                  (["out"], POINTER(c_void_p), "c")),
        COMMETHOD([], HRESULT, "GetMixFormat", (["out"], POINTER(c_void_p), "f")),
        COMMETHOD([], HRESULT, "GetDevicePeriod", (["out"], POINTER(c_longlong), "a"), (["out"], POINTER(c_longlong), "b")),
        COMMETHOD([], HRESULT, "Start"),
        COMMETHOD([], HRESULT, "Stop"),
        COMMETHOD([], HRESULT, "Reset"),
        COMMETHOD([], HRESULT, "SetEventHandle", (["in"], c_void_p, "h")),
        COMMETHOD([], HRESULT, "GetService", (["in"], POINTER(GUID), "iid"), (["out"], POINTER(c_void_p), "obj")),
    ]


class IAudioCaptureClient(IUnknown):
    _iid_ = GUID("{C8ADBD64-E71E-48a0-A4DE-185C395CD317}")
    _methods_ = [
        COMMETHOD([], HRESULT, "GetBuffer", (["out"], POINTER(POINTER(c_byte)), "data"), (["out"], POINTER(c_uint), "frames"),
                  (["out"], POINTER(c_ulong), "flags"), (["out"], POINTER(c_ulonglong), "devpos"),
                  (["out"], POINTER(c_ulonglong), "qpc")),
        COMMETHOD([], HRESULT, "ReleaseBuffer", (["in"], c_uint, "frames")),
        COMMETHOD([], HRESULT, "GetNextPacketSize", (["out"], POINTER(c_uint), "n")),
    ]


class _ActParams(Structure):  # AUDIOCLIENT_ACTIVATION_PARAMS
    _fields_ = [("ActivationType", c_int), ("TargetProcessId", c_ulong), ("ProcessLoopbackMode", c_int)]


class _Blob(Structure):
    _fields_ = [("cbSize", c_ulong), ("pBlobData", c_void_p)]


class _PropVariant(Structure):
    _fields_ = [("vt", c_ushort), ("r1", c_ushort), ("r2", c_ushort), ("r3", c_ushort), ("blob", _Blob)]


class _Handler(COMObject):
    # must be agile: Windows calls it from a worker thread
    _com_interfaces_ = [IActivateAudioInterfaceCompletionHandler, IAgileObject]

    def __init__(self):
        super().__init__()
        self.done = threading.Event()

    def ActivateCompleted(self, this, op):
        self.done.set()
        return 0


_mmdevapi = ctypes.WinDLL("Mmdevapi.dll")
_mmdevapi.ActivateAudioInterfaceAsync.argtypes = [c_wchar_p, POINTER(GUID), POINTER(_PropVariant), c_void_p, POINTER(c_void_p)]
_mmdevapi.ActivateAudioInterfaceAsync.restype = HRESULT
_k32 = ctypes.windll.kernel32
_k32.CreateEventW.restype = c_void_p
_k32.WaitForSingleObject.argtypes = [c_void_p, c_ulong]


class ProcessCapture:
    def __init__(self, pid, include_tree=True):
        self.pid = pid
        self.mode = 0 if include_tree else 1
        self.client = None
        self.cap = None
        self.event = None

    def start(self):
        try:
            comtypes.CoInitializeEx(comtypes.COINIT_MULTITHREADED)
        except OSError:
            pass  # this thread already has COM (STA is fine: the handler is agile)
        params = _ActParams(1, self.pid, self.mode)  # 1 = PROCESS_LOOPBACK
        pv = _PropVariant(65, 0, 0, 0, _Blob(sizeof(params), ctypes.addressof(params)))  # VT_BLOB
        handler = _Handler()
        hptr = handler.QueryInterface(IActivateAudioInterfaceCompletionHandler)
        op = c_void_p()
        _mmdevapi.ActivateAudioInterfaceAsync("VAD\\Process_Loopback", byref(IAudioClient._iid_), byref(pv),
                                              hptr, byref(op))
        if not handler.done.wait(5):
            raise OSError("process loopback activation timed out")
        opi = cast(op, POINTER(IActivateAudioInterfaceAsyncOperation))
        hr, unk = opi.GetActivateResult()
        if hr != 0:
            raise OSError("process loopback activation failed 0x%08x" % (hr & 0xFFFFFFFF))
        self.client = unk.QueryInterface(IAudioClient)
        # 32-bit float: no quantisation noise even when the app's own volume is turned way down
        fmt = WAVEFORMATEX(3, CHANNELS, RATE, RATE * CHANNELS * 4, CHANNELS * 4, 32, 0)
        flags = 0x00020000 | 0x00040000 | 0x80000000 | 0x08000000  # LOOPBACK|EVENTCALLBACK|AUTOCONVERTPCM|SRC_DEFAULT_QUALITY
        self.client.Initialize(0, flags, 200000, 0, byref(fmt), None)  # 20 ms buffer
        self.event = _k32.CreateEventW(None, False, False, None)
        self.client.SetEventHandle(self.event)
        ptr = self.client.GetService(byref(IAudioCaptureClient._iid_))
        self.cap = cast(ptr, POINTER(IAudioCaptureClient))
        self.client.Start()
        self._keep = (handler, hptr, op)

    def read(self, timeout=0.1):
        """All audio available now as float32 (n, 2); None if nothing arrived in time."""
        _k32.WaitForSingleObject(self.event, int(timeout * 1000))
        chunks = []
        while True:
            n = self.cap.GetNextPacketSize()
            if not n:
                break
            data, frames, flags, _, _ = self.cap.GetBuffer()
            if frames:
                if flags & 0x2:  # AUDCLNT_BUFFERFLAGS_SILENT
                    chunks.append(np.zeros((frames, CHANNELS), np.float32))
                else:
                    raw = ctypes.string_at(data, frames * CHANNELS * 4)
                    chunks.append(np.frombuffer(raw, np.float32).reshape(-1, CHANNELS).copy())
            self.cap.ReleaseBuffer(frames)
        return np.concatenate(chunks) if chunks else None

    def stop(self):
        try:
            if self.client:
                self.client.Stop()
        except Exception:
            pass
        if self.event:
            _k32.CloseHandle(c_void_p(self.event))
        self.client = self.cap = self.event = None


def root_pid(name="spotify.exe"):
    """The top process of an app (its children are captured with it)."""
    import psutil
    procs = [p for p in psutil.process_iter(["name", "ppid"]) if (p.info["name"] or "").lower() == name]
    pids = {p.pid for p in procs}
    for p in procs:
        if p.info["ppid"] not in pids:
            return p.pid
    return procs[0].pid if procs else None

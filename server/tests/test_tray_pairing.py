"""Exercise the actual Windows controls with a dummy code and an isolated Tk root."""

import multiprocessing
import os
import time
import unittest
from types import SimpleNamespace


@unittest.skipUnless(os.name == "nt", "Windows tray")
class TrayPairing(unittest.TestCase):
    def test_immediate_reopen_after_pipe_disconnect_before_process_exit(self):
        from room_server.pairing_window import PairingWindow

        window = PairingWindow()
        self.addCleanup(window.close)
        window.process = multiprocessing.current_process()
        window.channel, previous = multiprocessing.Pipe()
        previous.close()
        server = SimpleNamespace(port=18820, relay=None, pair_code="123456",
                                 expires=time.monotonic() + 300, attempts=0)
        window.show(server)
        self.assertNotEqual(window.process.pid, os.getpid())

    def test_refresh_keeps_one_window_and_confirm_destroys_it(self):
        from room_server.pairing_window import PairingView

        closed = []
        # Capturing view here forms a cycle through before_close. A later GC
        # on a worker thread can then destroy the Tcl interpreter off-thread.
        view = PairingView(before_close=lambda: closed.append(root.winfo_exists()))
        root = view.root
        try:
            view.show("012345", time.monotonic() + 300, 18700, "")
            root.update()
            window = root.winfo_id()
            view.show("987654", time.monotonic() + 12, 18700, "relay · Laptop")
            root.update()
            self.assertEqual(root.winfo_id(), window)
            self.assertEqual("".join(label["text"] for label in view.digits), "987654")
            view.confirm.event_generate("<Enter>")
            view.confirm.event_generate("<ButtonPress-1>", x=12, y=12)
            view.confirm.event_generate("<ButtonRelease-1>", x=12, y=12)
            self.assertEqual(closed, [True])
            self.assertFalse(root.tk.call("info", "commands", "."))
        finally:
            if root.tk.call("info", "commands", "."):
                root.destroy()

    def test_enter_escape_and_window_close_all_destroy_the_dialog(self):
        from room_server.pairing_window import PairingView

        for key in ("<Return>", "<Escape>", "WM_DELETE_WINDOW"):
            with self.subTest(key=key):
                view = PairingView()
                root = view.root
                view.show("012345", time.monotonic() + 30, 18820, "")
                root.focus_force()
                root.update()
                if key == "WM_DELETE_WINDOW":
                    root.tk.call(root.protocol(key))
                else:
                    root.event_generate(key)
                self.assertFalse(root.tk.call("info", "commands", "."))

    def test_expired_or_consumed_code_cannot_be_copied(self):
        from room_server.pairing_window import PairingView

        view = PairingView()
        self.addCleanup(view.root.destroy)
        for deadline in (time.monotonic() - 1, time.monotonic() + 300):
            view.show("012345", deadline, 18820, "")
            if deadline > time.monotonic():
                view.invalidate("已使用")
            self.assertEqual(view.copy["state"], "disabled")
            self.assertTrue(all(label["text"] == "–" for label in view.digits))

    def test_tray_reuses_the_live_dialog_and_revokes_a_used_code(self):
        from room_server.pairing_window import PairingWindow

        server = SimpleNamespace(port=18820, relay=None, pair_code="012345",
                                 expires=time.monotonic() + 300, attempts=0)
        window = PairingWindow()
        self.addCleanup(window.close)
        window.show(server)
        pid = window.process.pid
        server.pair_code = "654321"
        window.show(server)
        self.assertEqual(window.process.pid, pid)
        server.pair_code = None
        window.check(server)
        self.assertFalse(window.code)

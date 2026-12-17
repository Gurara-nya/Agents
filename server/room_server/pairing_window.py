"""Single-instance Windows pairing window. Keep Tk off the host and tray event loops."""

import asyncio
import math
import multiprocessing
import time


class PairingWindow:
    def __init__(self):
        self.process = self.channel = self.code = self.timer = None

    def _is_open(self):
        # Windows can close the child's pipe while its process is still exiting.
        try:
            return self.channel is not None and self.process.is_alive() and not self.channel.poll()
        except (EOFError, OSError):
            return False

    def show(self, server):
        relay = server.relay
        cfg = relay.cfg if relay else {}
        remote = ""
        if cfg.get("enabled") and cfg.get("server"):
            remote = f"{cfg['server']}:{cfg['port']}  ·  {relay.display_name}"
        # Pass secrets only through the private pipe, never the command line or a file.
        data = (server.pair_code, server.expires, server.port, remote)
        if self._is_open():
            try:
                self.channel.send(data)
                self.code = server.pair_code
                return
            except (EOFError, OSError):
                pass
        self.close()
        self.code = server.pair_code
        ctx = multiprocessing.get_context("spawn")
        self.channel, child = ctx.Pipe()
        self.process = ctx.Process(target=_run_window, args=(child,), daemon=True)
        try:
            self.process.start()
            self.channel.send(data)
        finally:
            child.close()
        self.check(server)

    def check(self, server):
        if self.timer:
            self.timer.cancel()
            self.timer = None
        if not self._is_open():
            self.close()
            return
        if self.code and (self.code != server.pair_code or server.attempts >= 8):
            try:
                self.channel.send("已配对" if not server.pair_code else "已失效")
            except (EOFError, OSError):
                self.close()
                return
            self.code = None
        if self.code and time.monotonic() >= server.expires:
            self.code = None
        try:
            loop = asyncio.get_running_loop()
        except RuntimeError:
            return
        self.timer = loop.call_later(0.5, self.check, server)

    def close(self):
        if self.timer:
            self.timer.cancel()
        if self.channel:
            self.channel.close()
        self.channel = self.process = self.timer = self.code = None


def _run_window(channel):
    import ctypes

    ctypes.windll.user32.SetProcessDPIAware()
    view = PairingView(before_close=channel.close)

    def receive():
        try:
            while channel.poll():
                data = channel.recv()
                if isinstance(data, str):
                    view.invalidate(data)
                else:
                    view.show(*data)
        except (OSError, EOFError):
            view.close()
            return
        view.root.after(100, receive)

    try:
        receive()
        view.root.mainloop()
    finally:
        channel.close()


def _dark_mode():
    import winreg

    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize") as key:
            return not winreg.QueryValueEx(key, "AppsUseLightTheme")[0]
    except OSError:
        return False


class PairingView:
    def __init__(self, before_close=None):
        import tkinter as tk
        from importlib.resources import files
        from PIL import Image, ImageDraw, ImageTk

        root = self.root = tk.Tk()
        self.before_close = before_close
        root.withdraw()
        root.title("AgentsHost 配对")
        root.resizable(False, False)
        root.protocol("WM_DELETE_WINDOW", self.close)
        root.bind("<Escape>", self.close)
        root.bind("<Return>", self.close)
        self.code = ""
        self.copied_until = 0
        dark = _dark_mode()
        bg, surface, text, muted, ink = (
            ("#151820", "#222937", "#F5F7FF", "#A6B2C9", "#A8B8FF") if dark else
            ("#F5F7FC", "#FFFFFF", "#162039", "#53607A", "#4156C5")
        )
        root.configure(bg=bg)
        scale = root.winfo_fpixels("1i") / 96
        def px(x):
            return round(x * scale)

        # Anti-aliased backgrounds only. Keep live text, tab focus and native
        # button activation (including keyboard and accessibility actions).
        self.images = []

        def tile(width, height, radius, fill):
            size = (px(width), px(height))
            w, h = (size[0] * 3, size[1] * 3)
            image = Image.new("RGB", (w, h), bg)
            ImageDraw.Draw(image).rounded_rectangle((0, 0, w - 1, h - 1), px(radius) * 3, fill)
            photo = ImageTk.PhotoImage(image.resize(size, Image.Resampling.LANCZOS), master=root)
            self.images.append(photo)
            return photo

        font = "Microsoft YaHei UI"

        with files("room_server").joinpath("agents.png").open("rb") as stream:
            icon = Image.open(stream).convert("RGBA").resize((px(36), px(36)), Image.Resampling.LANCZOS)
        self.icon = ImageTk.PhotoImage(icon, master=root)
        root.iconphoto(False, self.icon)
        page = tk.Frame(root, bg=bg, padx=px(24), pady=px(22))
        page.pack(fill="both")
        top = tk.Frame(page, bg=bg)
        top.pack(fill="x")
        tk.Label(top, image=self.icon, bg=bg, bd=0).pack(side="left", padx=(0, px(10)))
        tk.Label(top, text="配对新设备", font=(font, 14, "bold"), bg=bg, fg=text).pack(side="left")
        self.status = tk.Label(top, font=(font, 10, "bold"), fg=ink, bg=bg, bd=0, compound="center",
                               image=tile(95, 28, 14, "#2B3152" if dark else "#E5EAFD"))
        self.status.pack(side="right")
        tk.Label(page, text="在 Agents 客户端输入下方的一次性配对码", bg=bg,
                 fg=muted, font=(font, 10)).pack(anchor="w", pady=(px(12), px(14)))
        strip = tk.Frame(page, bg=bg)
        strip.pack()
        self.digits = []
        digit_bg = tile(50, 62, 11, surface)
        for i in range(6):
            label = tk.Label(strip, image=digit_bg, compound="center", bg=bg, bd=0, padx=0, pady=0,
                             fg=text, font=("Segoe UI", 24, "bold"))
            label.pack(side="left", padx=(px(16 if i == 3 else 6) if i else 0, 0))
            self.digits.append(label)

        self.local = tk.Label(page, font=(font, 10), bg=bg, fg=muted)
        self.local.pack(anchor="w", pady=(px(16), 0))
        self.remote = tk.Label(page, font=(font, 10), bg=bg, fg=muted, wraplength=px(338), justify="left")
        self.remote.pack(anchor="w")
        actions = tk.Frame(page, bg=bg)
        actions.pack(fill="x", pady=(px(18), 0))
        actions.columnconfigure((0, 1), weight=1, uniform="action")
        options = dict(relief="flat", bd=0, bg=bg, compound="center", activebackground=bg,
                       font=(font, 10, "bold"), padx=0, pady=0, cursor="hand2")
        self.copy = tk.Button(actions, text="复制配对码", command=self._copy, fg=ink,
                              image=tile(162, 40, 11, surface), activeforeground=ink, **options)
        self.copy.grid(row=0, column=0, sticky="ew", padx=(0, px(5)))
        self.confirm = tk.Button(actions, text="确定", command=self.close, fg="white",
                                 image=tile(162, 40, 11, "#4F5FE1"), activeforeground="white", **options)
        self.confirm.grid(row=0, column=1, sticky="ew", padx=(px(5), 0))
        for button, hover in ((self.copy, "#333B56" if dark else "#E9EDFF"), (self.confirm, "#394ACF")):
            idle = button["image"]
            active = tile(162, 40, 11, hover)
            button.bind("<Enter>", lambda e, image=active: e.widget.configure(image=image))
            button.bind("<Leave>", lambda e, image=idle: e.widget.configure(image=image))
        root.after(250, self._tick)

    def close(self, _event=None):
        # Stop accepting updates before the window disappears. Otherwise a
        # quick second tray click can send the new code to an exiting child.
        if self.before_close:
            self.before_close()
        self.root.destroy()

    def show(self, code, expires, port, remote):
        self.code, self.expires = code, expires
        self.copied_until = 0
        for digit, number in zip(self.digits, code):
            digit.configure(text=number)
        self.local.configure(text=f"本机地址    http://127.0.0.1:{port}")
        self.remote.configure(text=f"远程主机    {remote}" if remote else "配对后，此设备可直接连接。")
        self.copy.configure(state="normal", text="复制配对码")
        self._update()
        root = self.root
        if root.state() == "withdrawn":
            root.update_idletasks()
            x = (root.winfo_screenwidth() - root.winfo_reqwidth()) // 2
            y = (root.winfo_screenheight() - root.winfo_reqheight()) // 2
            root.geometry(f"+{max(0, x)}+{max(0, y)}")
        root.deiconify()
        root.lift()
        root.focus_set()

    def invalidate(self, reason):
        self.code = ""
        self.status.configure(text=reason)
        self.copy.configure(state="disabled", text="复制配对码")
        for digit in self.digits:
            digit.configure(text="–")

    def _update(self):
        if not self.code:
            return
        now = time.monotonic()
        left = math.ceil(self.expires - now)
        if left <= 0:
            self.invalidate("已过期")
            return
        self.status.configure(text=f"剩余 {left // 60:02d}:{left % 60:02d}")
        if self.copied_until and now >= self.copied_until:
            self.copy.configure(text="复制配对码")
            self.copied_until = 0

    def _tick(self):
        self._update()
        self.root.after(250, self._tick)

    def _copy(self):
        self._update()
        if self.code:
            self.root.clipboard_clear()
            self.root.clipboard_append(self.code)
            self.copy.configure(text="已复制")
            self.copied_until = time.monotonic() + 1.6

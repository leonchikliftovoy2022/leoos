#!/usr/bin/env bash
# ============================================================
#  LeoOs 26 — сборочный скрипт v3 (всё в одном файле)
#  Создаёт загрузочный ISO-образ leoos-26.iso:
#  ядро Linux + рабочий стол LeoShell + мастер первичной настройки
#  (вы становитесь главным администратором) + жёсткая кастомизация.
#
#  Нужно: любой Linux (Ubuntu/Debian) ИЛИ WSL2 в Windows,
#  ~10 ГБ свободного места, интернет, права sudo.
#  Запуск:  sudo bash build-leoos-v3.sh
#  Результат: файл leoos-26.iso в текущей папке (~1,5-2 ГБ)
# ============================================================
set -euo pipefail

LEO_CODENAME="noble"
LEO_MIRROR="http://archive.ubuntu.com/ubuntu"
ROOTFS="$PWD/leo-rootfs"
STAGE="$PWD/leo-staging"
ISO_DIR="$PWD/leo-iso"
OUT_ISO="$PWD/leoos-26.iso"

log() { echo -e "\n=== $* ==="; }

[ "$(id -u)" -eq 0 ] || { echo "Запустите с правами root: sudo bash build-leoos-v3.sh"; exit 1; }

FREE_GB=$(df -BG --output=avail "$PWD" | tail -1 | tr -dc '0-9')
if [ "${FREE_GB:-0}" -lt 8 ]; then
  echo "В этой папке только ${FREE_GB} ГБ свободно, а нужно минимум 8 ГБ."
  echo "Перейдите в терминале в папку на диске побольше (cd ...) и запустите там."
  exit 1
fi
echo "Свободно ${FREE_GB} ГБ. Сборка займёт примерно 20-60 минут."

log "Проверяю инструменты сборки"
BUILD_PKGS="debootstrap squashfs-tools xorriso grub-pc-bin grub-efi-amd64-bin mtools rsync python3 python3-pil dosfstools parted"
MISSING=""
for p in $BUILD_PKGS; do
  dpkg -s "$p" >/dev/null 2>&1 || MISSING="$MISSING $p"
done
if [ -n "$MISSING" ]; then
  apt-get update
  apt-get install -y $MISSING
fi

log "Генерирую логотип и обои (буква L на голубом фоне)"
rm -rf "$STAGE" && mkdir -p "$STAGE"
cat > "$STAGE/gen_logo.py" <<'LEO_PYEOF'
#!/usr/bin/env python3
from PIL import Image, ImageDraw, ImageFont
import os

def gradient(w, h, top, bottom):
    img = Image.new("RGB", (w, h))
    d = ImageDraw.Draw(img)
    for y in range(h):
        t = y / max(1, h - 1)
        c = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
        d.line([(0, y), (w, y)], fill=c)
    return img

def draw_L(d, cx, top, bottom, lw, color):
    d.rectangle([cx - lw, top, cx, bottom], fill=color)
    d.rectangle([cx - lw, bottom - lw, cx + int(lw * 1.7), bottom], fill=color)

def font(size):
    for p in ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
              "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf"):
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()

TOP = (64, 196, 255)
BOTTOM = (13, 88, 140)

img = gradient(1920, 1080, TOP, BOTTOM)
d = ImageDraw.Draw(img)
draw_L(d, 960, 160, 780, 110, (255, 255, 255))
txt = "LeoOs 26"
f = font(90)
bb = d.textbbox((0, 0), txt, font=f)
d.text((960 - (bb[2] - bb[0]) // 2, 850), txt, font=f, fill=(255, 255, 255))
img.save("logo.png")

icon = gradient(512, 512, TOP, BOTTOM)
d2 = ImageDraw.Draw(icon)
draw_L(d2, 300, 70, 430, 60, (255, 255, 255))
icon.save("logo-icon.png")

img.resize((640, 360)).save("grub-logo.png")
print("Логотипы LeoOs созданы")
LEO_PYEOF
python3 "$STAGE/gen_logo.py"
cp "$PWD/logo.png" "$STAGE/logo.png"
cp "$PWD/grub-logo.png" "$STAGE/grub-logo.png"

log "Создаю базовую систему (10-30 минут, качается из интернета)"
[ -d "$ROOTFS" ] || debootstrap --variant=minbase --arch=amd64 "$LEO_CODENAME" "$ROOTFS" "$LEO_MIRROR"

for fs in dev proc sys; do mount --bind "/$fs" "$ROOTFS/$fs"; done
mount --bind "$STAGE" "$ROOTFS/chroot"
cleanup() { umount -l "$ROOTFS/chroot" "$ROOTFS/dev" "$ROOTFS/proc" "$ROOTFS/sys" 2>/dev/null || true; }
trap cleanup EXIT

cat > "$STAGE/leo-shell.py" <<'LEO_SHELLEOF'
#!/usr/bin/env python3
# LeoShell 3 — рабочий стол LeoOs 26 (живая кастомизация)
import json, os, shlex, subprocess, time
import tkinter as tk
from tkinter import simpledialog, messagebox

CONF_DIR = os.path.expanduser("~/.leoos")
CONF = os.path.join(CONF_DIR, "config.json")
CUSTOM_CONF = os.path.join(CONF_DIR, "apps.json")
FLAG = "/var/lib/leoos/first-setup-done"

DEFAULTS = {
    "lang": "ru", "accent": "#2AA7DF", "theme": "dark",
    "wallpaper": "sky", "wallpaper_file": "", "font_scale": 1.0,
    "cols": 5, "clock_seconds": True, "transparency": False,
}

STR = {
 "ru": dict(search="Поиск...", power="Выключить", reboot="Перезагрузить",
            settings="Настройки", addapp="+ Приложение",
            off_q="Выключить компьютер?", rebo_q="Перезагрузить компьютер?",
            err="Не удалось запустить: %s"),
 "en": dict(search="Search...", power="Power off", reboot="Reboot",
            settings="Settings", addapp="+ Add app",
            off_q="Power off the computer?", rebo_q="Reboot the computer?",
            err="Failed to launch: %s"),
}

FALLBACK = [("Терминал", "xterm"), ("Файлы", "pcmanfm"), ("Блокнот", "leafpad")]

def load_conf():
    c = dict(DEFAULTS)
    try:
        c.update(json.load(open(CONF, encoding="utf-8")))
    except Exception:
        pass
    return c

def save_conf(c):
    os.makedirs(CONF_DIR, exist_ok=True)
    json.dump(c, open(CONF, "w", encoding="utf-8"), ensure_ascii=False, indent=2)

def load_custom():
    try:
        data = json.load(open(CUSTOM_CONF, encoding="utf-8"))
        return [(a.get("name", ""), a.get("cmd", "")) for a in data
                if a.get("name") and a.get("cmd")]
    except Exception:
        return []

def save_custom(apps):
    os.makedirs(CONF_DIR, exist_ok=True)
    json.dump([{"name": n, "cmd": c} for n, c in apps], open(CUSTOM_CONF, "w",
              encoding="utf-8"), ensure_ascii=False, indent=2)

def colors(conf):
    acc = conf["accent"]
    if conf["theme"] == "light":
        return dict(bg="#EAF4FB", top="#FFFFFF", topfg="#10354F",
                    btn="#D9EAF7", btnfg="#10354F", active=acc,
                    activefg="#FFFFFF", entry="#FFFFFF", fg="#10354F",
                    sub="#4A6B82")
    return dict(bg="#0E3A5D", top="#0B2E4A", topfg="#FFFFFF",
                btn="#1C5E8F", btnfg="#FFFFFF", active=acc,
                activefg="#0A2A44", entry="#134B77", fg="#FFFFFF",
                sub="#BFE3F5")

def scan_desktop():
    found = {}
    d = "/usr/share/applications"
    if os.path.isdir(d):
        for fn in sorted(os.listdir(d)):
            if not fn.endswith(".desktop"):
                continue
            name = None; cmd = None; hidden = False
            try:
                for line in open(os.path.join(d, fn), encoding="utf-8",
                                 errors="ignore"):
                    line = line.strip()
                    if line.startswith("Name="): name = line[5:]
                    elif line.startswith("Exec="): cmd = line[5:]
                    elif line == "NoDisplay=true": hidden = True
            except OSError:
                continue
            if not name or not cmd or hidden:
                continue
            try:
                parts = shlex.split(cmd)
            except ValueError:
                continue
            if parts:
                found[name] = parts[0]
    return sorted(found.items())

class LeoShell(tk.Tk):
    def __init__(self):
        tk.Tk.__init__(self)
        self.title("LeoOs 26")
        self.attributes("-fullscreen", True)
        self.conf = load_conf()
        self._mtime = self._conf_mtime()
        base = scan_desktop() or FALLBACK
        have = dict(base)
        for n, c in load_custom():
            have.setdefault(n, c)
        self.apps = list(have.items())
        self.query = ""
        self.build_top()
        self.build_grid()
        self.tick_clock()
        self.poll_conf()

    def _conf_mtime(self):
        try:
            return os.path.getmtime(CONF)
        except OSError:
            return 0

    def build_top(self):
        for w in self.winfo_children():
            w.destroy()
        T = colors(self.conf)
        L = STR.get(self.conf["lang"], STR["ru"])
        sc = float(self.conf["font_scale"])
        f_title = max(12, int(18 * sc)); f_small = max(9, int(12 * sc))
        try:
            self.attributes("-alpha", 0.94 if self.conf["transparency"] else 1.0)
        except Exception:
            pass
        top = tk.Frame(self, bg=T["top"], height=64)
        top.pack(fill="x", side="top")
        tk.Label(top, text="LeoOs 26", font=("DejaVu Sans", f_title, "bold"),
                 bg=T["top"], fg=T["active"]).pack(side="left", padx=20)
        self.clock = tk.Label(top, text="", font=("DejaVu Sans", f_small),
                              bg=T["top"], fg=T["sub"])
        self.clock.pack(side="right", padx=20)
        for text, fn in ((L["power"], self.power_off),
                         (L["reboot"], self.reboot),
                         (L["settings"], self.open_settings),
                         (L["addapp"], self.add_app)):
            tk.Button(top, text=text, command=fn, bg=T["btn"], fg=T["btnfg"],
                      activebackground=T["active"], activeforeground=T["activefg"],
                      relief="flat", padx=10,
                      font=("DejaVu Sans", f_small)).pack(side="right", padx=3, pady=14)
        self.search = tk.Entry(top, font=("DejaVu Sans", f_small), width=26,
                               bg=T["entry"], fg=T["fg"],
                               insertbackground=T["fg"], relief="flat")
        self.search.pack(side="right", padx=10, pady=14)
        self.search.insert(0, L["search"])
        self.search.bind("<FocusIn>", lambda e: self.search.delete(0, "end"))
        self.search.bind("<KeyRelease>", self.on_search)
        self.grid_frame = tk.Frame(self, bg=T["bg"])
        self.grid_frame.pack(fill="both", expand=True)

    def build_grid(self):
        for w in self.grid_frame.winfo_children():
            w.destroy()
        T = colors(self.conf)
        sc = float(self.conf["font_scale"])
        f_btn = max(8, int(12 * sc))
        cols = int(self.conf["cols"])
        shown = [(n, c) for n, c in self.apps
                 if self.query.lower() in n.lower()]
        for i, (name, cmd) in enumerate(shown):
            r, c = divmod(i, cols)
            tk.Button(self.grid_frame, text=name,
                      font=("DejaVu Sans", f_btn), bg=T["btn"], fg=T["btnfg"],
                      activebackground=T["active"], activeforeground=T["activefg"],
                      relief="flat", width=18, pady=12,
                      command=lambda cmd=cmd: self.launch(cmd)
                      ).grid(row=r, column=c, padx=12, pady=12, sticky="nsew")
        for c in range(cols):
            self.grid_frame.columnconfigure(c, weight=1)

    def launch(self, cmd):
        try:
            subprocess.Popen(shlex.split(cmd))
        except Exception as e:
            messagebox.showerror("LeoOs", STR.get(self.conf["lang"],
                                 STR["ru"])["err"] % e)

    def power_off(self):
        L = STR.get(self.conf["lang"], STR["ru"])
        if messagebox.askyesno("LeoOs", L["off_q"]):
            subprocess.call(["systemctl", "poweroff"])

    def reboot(self):
        L = STR.get(self.conf["lang"], STR["ru"])
        if messagebox.askyesno("LeoOs", L["rebo_q"]):
            subprocess.call(["systemctl", "reboot"])

    def open_settings(self):
        subprocess.Popen(["python3", "/opt/leoos/leo-settings.py"])

    def add_app(self):
        name = simpledialog.askstring("LeoOs", "Название:", parent=self)
        if not name:
            return
        cmd = simpledialog.askstring("LeoOs", "Команда запуска:", parent=self)
        if not cmd:
            return
        self.custom = load_custom()
        self.custom.append((name.strip(), cmd.strip()))
        save_custom(self.custom)
        self.apps.append((name.strip(), cmd.strip()))
        self.build_grid()

    def on_search(self, event=None):
        self.query = self.search.get()
        self.build_grid()

    def poll_conf(self):
        m = self._conf_mtime()
        if m != self._mtime:
            self._mtime = m
            self.conf = load_conf()
            self.build_top()
            self.build_grid()
        self.after(2000, self.poll_conf)

    def tick_clock(self):
        fmt = "%H:%M:%S   %d.%m.%Y" if self.conf["clock_seconds"] \
              else "%H:%M   %d.%m.%Y"
        self.clock.config(text=time.strftime(fmt))
        self.after(1000, self.tick_clock)

if __name__ == "__main__":
    if not os.path.exists(FLAG):
        subprocess.call(["python3", "/opt/leoos/leo-firstsetup.py"])
        if not os.path.exists(FLAG):
            try:
                os.makedirs("/var/lib/leoos", exist_ok=True)
                open(FLAG, "w").write("skipped")
            except OSError:
                pass
    LeoShell().mainloop()

LEO_SHELLEOF
cat > "$STAGE/leo-firstsetup.py" <<'LEO_FIRSTEOF'
#!/usr/bin/env python3
# leo-firstsetup — мастер первичной настройки LeoOs 26
# Запускается от пользователя; корневые действия делает leo-apply-setup через sudo.
import json, os, pwd, subprocess
import tkinter as tk
from tkinter import colorchooser, filedialog, messagebox

APPLY = "/opt/leoos/leo-apply-setup.py"
TMP_STATE = "/tmp/leo-setup.json"

WALL_RGB = {
    "sky":    ((64,196,255),  (13,88,140)),
    "ocean":  ((0,180,216),   (3,60,90)),
    "forest": ((56,200,125),  (15,80,60)),
    "sunset": ((255,159,64),  (140,40,80)),
    "grape":  ((168,120,255), (60,30,120)),
    "carbon": ((90,98,110),   (25,28,33)),
    "snow":   ((235,245,252), (168,205,230)),
}
ACCENTS = ["#2AA7DF", "#35C46E", "#FF8A3D", "#8A6CFF",
           "#FF5C7A", "#FFD23D", "#00B8A9", "#FFFFFF"]
TZS = ["Europe/Moscow", "Europe/Kaliningrad", "Europe/Minsk", "Europe/Samara",
       "Asia/Yekaterinburg", "Asia/Novosibirsk", "Asia/Irkutsk",
       "Asia/Vladivostok", "UTC"]

TR = {
 "ru": dict(
  title="Первичная настройка",
  hello="Добро пожаловать в LeoOs 26!",
  hello2="Мастер настроит систему под вас за пару минут.\nВы станете главным администратором этой системы.",
  next="Далее >", back="< Назад", finish="Завершить",
  lang_q="Выберите язык интерфейса:",
  kb_q="Раскладка клавиатуры:",
  kb_us="Только английская (US)",
  kb_ru="Английская + русская (US+RU)",
  tz_q="Часовой пояс:",
  acc_q="Главный администратор",
  acc_hint="Этот аккаунт получит полные права в системе (sudo).",
  new_user="Создать мой аккаунт",
  keep_leo="Оставить аккаунт leo (пароль: leo)",
  uname="Имя пользователя:", pw="Пароль:", pw2="Повторите пароль:",
  rootpw="Пароль root (необязательно):",
  admin_flag="Права главного администратора (sudo)",
  look_q="Кастомизация системы",
  accent="Акцентный цвет:",
  custom_color="Свой цвет...",
  theme="Тема:", dark="Тёмная", light="Светлая",
  wall="Обои:", custom_img="Своя картинка...",
  font="Размер текста:", f_small="Мелкий", f_norm="Обычный", f_big="Крупный",
  cols="Колонок в меню приложений:",
  secs="Показывать секунды в часах",
  transp="Полупрозрачные эффекты",
  done_t="Всё готово!",
  done_msg="Настройки сохранены.\nЕсли вы создали новый аккаунт — он станет активным\nпосле перезагрузки или установки системы на диск.",
  err_user="Имя: только латинские буквы, цифры и дефис.",
  err_exists="Такой пользователь уже есть — выберите другое имя.",
  err_pw="Пароли не совпадают или короче 4 символов.",
  apply_fail="Не удалось применить настройки через sudo. Продолжаем без этого.",
 ),
 "en": dict(
  title="First-run setup",
  hello="Welcome to LeoOs 26!",
  hello2="This wizard will set up your system in a couple of minutes.\nYou will become the main administrator.",
  next="Next >", back="< Back", finish="Finish",
  lang_q="Choose interface language:",
  kb_q="Keyboard layout:",
  kb_us="English only (US)",
  kb_ru="English + Russian (US+RU)",
  tz_q="Time zone:",
  acc_q="Main administrator",
  acc_hint="This account will have full system rights (sudo).",
  new_user="Create my account",
  keep_leo="Keep account leo (password: leo)",
  uname="Username:", pw="Password:", pw2="Repeat password:",
  rootpw="Root password (optional):",
  admin_flag="Main administrator rights (sudo)",
  look_q="System customization",
  accent="Accent color:",
  custom_color="Custom color...",
  theme="Theme:", dark="Dark", light="Light",
  wall="Wallpaper:", custom_img="Custom image...",
  font="Text size:", f_small="Small", f_norm="Normal", f_big="Large",
  cols="App menu columns:",
  secs="Show seconds in clock",
  transp="Transparency effects",
  done_t="All done!",
  done_msg="Settings saved.\nIf you created a new account, it becomes active\nafter reboot or disk installation.",
  err_user="Name: latin letters, digits and dash only.",
  err_exists="This user already exists — pick another name.",
  err_pw="Passwords do not match or are shorter than 4 characters.",
  apply_fail="Could not apply settings via sudo. Continuing anyway.",
 ),
}

class Wizard(tk.Tk):
    def __init__(self):
        tk.Tk.__init__(self)
        self.title("LeoOs 26")
        self.geometry("760x580")
        self.configure(bg="#0E3A5D")
        self.st = dict(lang="ru", kb="us,ru", tz="Europe/Moscow",
                       mode="new", username="", pw="", rootpw="", admin=True,
                       accent="#2AA7DF", theme="dark", wallpaper="sky",
                       wallpaper_file="", font_scale=1.0, cols=5,
                       clock_seconds=True, transparency=False)
        self._vars = {}
        self.steps = [self.f_welcome, self.f_lang, self.f_kb, self.f_tz,
                      self.f_account, self.f_look, self.f_done]
        self.step = 0
        self.body = tk.Frame(self, bg="#0E3A5D")
        self.body.pack(fill="both", expand=True, padx=30, pady=10)
        self.nav = tk.Frame(self, bg="#0B2E4A")
        self.nav.pack(fill="x", side="bottom")
        self.show()

    def s(self, k):
        return TR.get(self.st["lang"], TR["ru"])[k]

    def _var(self, key):
        v = self._vars.get(key)
        if v is None:
            v = tk.StringVar(value=str(self.st.get(key, "")))
            self._vars[key] = v
        else:
            v.set(str(self.st.get(key, "")))
        return v

    def show(self):
        for w in self.body.winfo_children():
            w.destroy()
        for w in self.nav.winfo_children():
            w.destroy()
        self.steps[self.step](self.body)
        if self.step > 0:
            tk.Button(self.nav, text=self.s("back"), command=self.prev,
                      bg="#134B77", fg="white", relief="flat", padx=14
                      ).pack(side="left", padx=10, pady=8)
        if self.step < len(self.steps) - 1:
            tk.Button(self.nav, text=self.s("next"), command=self.next,
                      bg="#2AA7DF", fg="#0A2A44", relief="flat", padx=16
                      ).pack(side="right", padx=10, pady=8)
        else:
            tk.Button(self.nav, text=self.s("finish"), command=self.finish,
                      bg="#2AA7DF", fg="#0A2A44", relief="flat", padx=16
                      ).pack(side="right", padx=10, pady=8)

    def prev(self):
        if self.step > 0:
            self.step -= 1
            self.show()

    def next(self):
        if self.step == 3 and self._tzlb.curselection():
            self.st["tz"] = TZS[self._tzlb.curselection()[0]]
        if self.step == 4 and not self.check_account():
            return
        if self.step < len(self.steps) - 1:
            self.step += 1
            self.show()

    def head(self, parent, text):
        tk.Label(parent, text="LeoOs 26 — " + self.s("title"),
                 font=("DejaVu Sans", 12), bg="#0E3A5D",
                 fg="#BFE3F5").pack(anchor="w")
        tk.Label(parent, text=text, font=("DejaVu Sans", 18, "bold"),
                 bg="#0E3A5D", fg="#2AA7DF").pack(anchor="w", pady=(6, 10))

    def f_welcome(self, p):
        tk.Label(p, text="L", font=("DejaVu Sans", 64, "bold"),
                 bg="#0E3A5D", fg="#2AA7DF").pack(pady=(30, 0))
        tk.Label(p, text=self.s("hello"), font=("DejaVu Sans", 16, "bold"),
                 bg="#0E3A5D", fg="white").pack(pady=8)
        tk.Label(p, text=self.s("hello2"), font=("DejaVu Sans", 11),
                 bg="#0E3A5D", fg="#BFE3F5", justify="center").pack()

    def f_lang(self, p):
        self.head(p, self.s("lang_q"))
        for val, lab in (("ru", "Русский"), ("en", "English")):
            tk.Radiobutton(p, text=lab, value=val, variable=self._var("lang"),
                           command=self.refresh_lang,
                           bg="#0E3A5D", fg="white", selectcolor="#134B77",
                           activebackground="#0E3A5D",
                           font=("DejaVu Sans", 13)
                           ).pack(anchor="w", padx=60, pady=6)

    def refresh_lang(self):
        self.st["lang"] = self._vars["lang"].get()
        self.show()

    def f_kb(self, p):
        self.head(p, self.s("kb_q"))
        for val, key in (("us", "kb_us"), ("us,ru", "kb_ru")):
            tk.Radiobutton(p, text=self.s(key), value=val,
                           variable=self._var("kb"), bg="#0E3A5D", fg="white",
                           selectcolor="#134B77", activebackground="#0E3A5D",
                           font=("DejaVu Sans", 13)
                           ).pack(anchor="w", padx=60, pady=6)

    def f_tz(self, p):
        self.head(p, self.s("tz_q"))
        lb = tk.Listbox(p, font=("DejaVu Sans", 12), height=8, bg="#134B77",
                        fg="white", selectbackground="#2AA7DF",
                        selectforeground="#0A2A44", relief="flat")
        for t in TZS:
            lb.insert("end", t)
        try:
            lb.selection_set(TZS.index(self.st["tz"]))
        except ValueError:
            lb.selection_set(0)
        lb.pack(padx=60, pady=8, fill="x")
        self._tzlb = lb

    def f_account(self, p):
        self.head(p, self.s("acc_q"))
        tk.Label(p, text=self.s("acc_hint"), bg="#0E3A5D", fg="#BFE3F5",
                 font=("DejaVu Sans", 11)).pack(anchor="w", padx=60)
        tk.Radiobutton(p, text=self.s("new_user"), value="new",
                       variable=self._var("mode"), command=self.acc_show,
                       bg="#0E3A5D", fg="white", selectcolor="#134B77",
                       activebackground="#0E3A5D",
                       font=("DejaVu Sans", 12)).pack(anchor="w", padx=60, pady=(10, 2))
        tk.Radiobutton(p, text=self.s("keep_leo"), value="keep",
                       variable=self._var("mode"), command=self.acc_show,
                       bg="#0E3A5D", fg="white", selectcolor="#134B77",
                       activebackground="#0E3A5D",
                       font=("DejaVu Sans", 12)).pack(anchor="w", padx=60, pady=2)
        self.acc_frame = tk.Frame(p, bg="#0E3A5D")
        self.acc_frame.pack(anchor="w", padx=60, pady=6)
        self.acc_show()

    def _entry(self, parent, label, row, val, show=""):
        tk.Label(parent, text=label, bg="#0E3A5D", fg="white",
                 font=("DejaVu Sans", 11)).grid(row=row, column=0, sticky="e",
                                                padx=6, pady=4)
        e = tk.Entry(parent, show=show, font=("DejaVu Sans", 11), width=24,
                     bg="#134B77", fg="white", insertbackground="white",
                     relief="flat")
        e.insert(0, val)
        e.grid(row=row, column=1, sticky="w", pady=4)
        return e

    def acc_show(self):
        self.st["mode"] = self._vars["mode"].get()
        for w in self.acc_frame.winfo_children():
            w.destroy()
        if self.st["mode"] != "new":
            return
        self.e_user = self._entry(self.acc_frame, self.s("uname"), 0,
                                  self.st.get("username", ""))
        self.e_pw = self._entry(self.acc_frame, self.s("pw"), 1, "", show="*")
        self.e_pw2 = self._entry(self.acc_frame, self.s("pw2"), 2, "", show="*")
        self.e_root = self._entry(self.acc_frame, self.s("rootpw"), 3, "", show="*")
        self.c_admin = tk.BooleanVar(value=True)
        tk.Checkbutton(self.acc_frame, text=self.s("admin_flag"),
                       variable=self.c_admin, bg="#0E3A5D", fg="white",
                       selectcolor="#134B77", activebackground="#0E3A5D"
                       ).grid(row=4, column=1, sticky="w", pady=4)

    def check_account(self):
        self.st["mode"] = self._vars["mode"].get()
        if self.st["mode"] != "new":
            return True
        u = self.e_user.get().strip()
        pw = self.e_pw.get()
        if not u or not all(ch.isalnum() or ch == "-" for ch in u):
            messagebox.showwarning("LeoOs", self.s("err_user"))
            return False
        try:
            pwd.getpwnam(u)
            messagebox.showwarning("LeoOs", self.s("err_exists"))
            return False
        except KeyError:
            pass
        if pw != self.e_pw2.get() or len(pw) < 4:
            messagebox.showwarning("LeoOs", self.s("err_pw"))
            return False
        self.st["username"] = u
        self.st["pw"] = pw
        self.st["rootpw"] = self.e_root.get()
        self.st["admin"] = bool(self.c_admin.get())
        return True

    def _swatch_row(self, p, cols, setter, extra=None):
        row = tk.Frame(p, bg="#0E3A5D")
        row.pack(anchor="w", padx=60, pady=4)
        for c in cols:
            tk.Button(row, bg=c, width=3, relief="flat",
                      activebackground=c, command=lambda c=c: setter(c)
                      ).pack(side="left", padx=2)
        if extra:
            tk.Button(row, text=extra[0], command=extra[1], bg="#134B77",
                      fg="white", relief="flat", padx=8).pack(side="left", padx=8)

    def f_look(self, p):
        self.head(p, self.s("look_q"))
        tk.Label(p, text=self.s("accent"), bg="#0E3A5D", fg="white").pack(anchor="w", padx=60, pady=(6, 0))
        self._swatch_row(p, ACCENTS, lambda c: self.st.update(accent=c))
        tk.Label(p, text=self.s("theme"), bg="#0E3A5D", fg="white").pack(anchor="w", padx=60, pady=(10, 0))
        row = tk.Frame(p, bg="#0E3A5D"); row.pack(anchor="w", padx=60)
        for val, key in (("dark", "dark"), ("light", "light")):
            tk.Radiobutton(row, text=self.s(key), value=val,
                           variable=self._var("theme"), bg="#0E3A5D",
                           fg="white", selectcolor="#134B77",
                           activebackground="#0E3A5D").pack(side="left", padx=6)
        tk.Label(p, text=self.s("wall"), bg="#0E3A5D", fg="white").pack(anchor="w", padx=60, pady=(10, 0))
        self._swatch_row(p, WALL_RGB, self.pick_wall,
                         extra=(self.s("custom_img"), self.custom_img))
        tk.Label(p, text=self.s("font"), bg="#0E3A5D", fg="white").pack(anchor="w", padx=60, pady=(10, 0))
        row = tk.Frame(p, bg="#0E3A5D"); row.pack(anchor="w", padx=60)
        for val, key in (("0.85", "f_small"), ("1.0", "f_norm"), ("1.2", "f_big")):
            tk.Radiobutton(row, text=self.s(key), value=val,
                           variable=self._var("font_scale"), bg="#0E3A5D",
                           fg="white", selectcolor="#134B77",
                           activebackground="#0E3A5D").pack(side="left", padx=6)
        tk.Label(p, text=self.s("cols"), bg="#0E3A5D", fg="white").pack(anchor="w", padx=60, pady=(10, 0))
        row = tk.Frame(p, bg="#0E3A5D"); row.pack(anchor="w", padx=60)
        for n in (3, 4, 5, 6, 7):
            tk.Radiobutton(row, text=str(n), value=str(n),
                           variable=self._var("cols"), bg="#0E3A5D",
                           fg="white", selectcolor="#134B77",
                           activebackground="#0E3A5D").pack(side="left", padx=4)
        self.v_secs = tk.BooleanVar(value=bool(self.st["clock_seconds"]))
        self.v_transp = tk.BooleanVar(value=bool(self.st["transparency"]))
        tk.Checkbutton(p, text=self.s("secs"), variable=self.v_secs,
                       bg="#0E3A5D", fg="white", selectcolor="#134B77",
                       activebackground="#0E3A5D").pack(anchor="w", padx=60, pady=(12, 0))
        tk.Checkbutton(p, text=self.s("transp"), variable=self.v_transp,
                       bg="#0E3A5D", fg="white", selectcolor="#134B77",
                       activebackground="#0E3A5D").pack(anchor="w", padx=60, pady=2)

    def pick_wall(self, key):
        self.st["wallpaper"] = key
        self.st["wallpaper_file"] = ""

    def custom_img(self):
        p = filedialog.askopenfilename(title="Wallpaper",
                                       filetypes=[("Images", "*.png *.jpg *.jpeg *.bmp")])
        if p:
            self.st["wallpaper"] = "custom"
            self.st["wallpaper_file"] = p

    def f_done(self, p):
        self.head(p, self.s("done_t"))
        tk.Label(p, text=self.s("done_msg"), bg="#0E3A5D", fg="white",
                 font=("DejaVu Sans", 12), justify="left").pack(anchor="w", padx=60)

    def finish(self):
        st = self.st
        st["lang"] = self._vars["lang"].get()
        st["kb"] = self._vars["kb"].get()
        st["tz"] = TZS[self._tzlb.curselection()[0]] if self._tzlb.curselection() else st["tz"]
        st["theme"] = self._vars["theme"].get()
        st["font_scale"] = float(self._vars["font_scale"].get())
        st["cols"] = int(self._vars["cols"].get())
        st["clock_seconds"] = bool(self.v_secs.get())
        st["transparency"] = bool(self.v_transp.get())
        conf = {k: st[k] for k in ("lang", "accent", "theme", "wallpaper",
                                   "wallpaper_file", "font_scale", "cols",
                                   "clock_seconds", "transparency")}
        json.dump(st, open(TMP_STATE, "w", encoding="utf-8"), ensure_ascii=False)
        os.chmod(TMP_STATE, 0o600)
        if subprocess.call(["sudo", "-n", "python3", APPLY]) != 0:
            messagebox.showwarning("LeoOs", self.s("apply_fail"))
        # живое применение в текущей сессии
        subprocess.call(["setxkbmap"] + st["kb"].split(","))
        try:
            save_conf_local(conf)
            apply_wall_local(conf)
        except Exception:
            pass
        self.destroy()

def save_conf_local(conf):
    d = os.path.expanduser("~/.leoos")
    os.makedirs(d, exist_ok=True)
    json.dump(conf, open(os.path.join(d, "config.json"), "w",
              encoding="utf-8"), ensure_ascii=False, indent=2)

def apply_wall_local(conf):
    from PIL import Image, ImageDraw
    d = os.path.expanduser("~/.leoos")
    os.makedirs(d, exist_ok=True)
    path = os.path.join(d, "wallpaper.png")
    src = conf.get("wallpaper_file", "")
    if conf.get("wallpaper") == "custom" and src and os.path.exists(src):
        import shutil
        shutil.copy(src, path)
    else:
        top, bottom = WALL_RGB.get(conf.get("wallpaper", "sky"), WALL_RGB["sky"])
        w, h = 1920, 1080
        img = Image.new("RGB", (w, h))
        dr = ImageDraw.Draw(img)
        for y in range(h):
            t = y / (h - 1)
            dr.line([(0, y), (w, y)],
                    fill=tuple(int(top[i] + (bottom[i] - top[i]) * t)
                               for i in range(3)))
        img.save(path)
    subprocess.Popen(["feh", "--bg-scale", path])

if __name__ == "__main__":
    Wizard().mainloop()

LEO_FIRSTEOF
cat > "$STAGE/leo-apply-setup.py" <<'LEO_APPLYEOF'
#!/usr/bin/env python3
# leo-apply-setup — применяет результат первичной настройки (запускается через sudo)
import json, os, pwd, shutil, subprocess, sys

FLAG = "/var/lib/leoos/first-setup-done"
STATE = "/tmp/leo-setup.json"

def run(cmd):
    return subprocess.call(cmd)

def chpasswd(line):
    p = subprocess.Popen(["chpasswd"], stdin=subprocess.PIPE)
    p.communicate(line.encode())

def make_wallpaper(path, key, src):
    if key == "custom" and src and os.path.exists(src):
        shutil.copy(src, path)
        return
    WALLS = {
        "sky":    ((64,196,255),  (13,88,140)),
        "ocean":  ((0,180,216),   (3,60,90)),
        "forest": ((56,200,125),  (15,80,60)),
        "sunset": ((255,159,64),  (140,40,80)),
        "grape":  ((168,120,255), (60,30,120)),
        "carbon": ((90,98,110),   (25,28,33)),
        "snow":   ((235,245,252), (168,205,230)),
    }
    try:
        from PIL import Image, ImageDraw
    except Exception:
        return
    top, bottom = WALLS.get(key, WALLS["sky"])
    w, h = 1920, 1080
    img = Image.new("RGB", (w, h))
    dr = ImageDraw.Draw(img)
    for y in range(h):
        t = y / (h - 1)
        dr.line([(0, y), (w, y)],
                fill=tuple(int(top[i] + (bottom[i] - top[i]) * t)
                           for i in range(3)))
    img.save(path)

def main():
    st = json.load(open(STATE, encoding="utf-8"))
    run(["timedatectl", "set-timezone", st.get("tz", "Europe/Moscow")])
    kbf = "/etc/default/keyboard"
    lines = []
    if os.path.exists(kbf):
        for line in open(kbf).read().splitlines():
            if not line.startswith("XKBLAYOUT="):
                lines.append(line)
    lines.append('XKBLAYOUT="%s"' % st.get("kb", "us,ru"))
    open(kbf, "w").write("\n".join(lines) + "\n")
    name = "leo"
    if st.get("mode") == "new" and st.get("username"):
        name = st["username"]
        try:
            pwd.getpwnam(name)
        except KeyError:
            run(["useradd", "-m", "-s", "/bin/bash", name])
        if st.get("pw"):
            chpasswd(name + ":" + st["pw"])
        if st.get("admin", True):
            run(["usermod", "-aG", "sudo,adm,audio,video", name])
        d = "/etc/systemd/system/getty@tty1.service.d"
        os.makedirs(d, exist_ok=True)
        open(os.path.join(d, "autologin.conf"), "w").write(
            "[Service]\nExecStart=\nExecStart=-/sbin/agetty -o '-p -- "
            + name + "' --noclear %I $TERM\n")
        run(["systemctl", "daemon-reload"])
    if st.get("rootpw"):
        chpasswd("root:" + st["rootpw"])
    home = "/home/" + name
    cdir = os.path.join(home, ".leoos")
    os.makedirs(cdir, exist_ok=True)
    conf = st.get("conf", {})
    json.dump(conf, open(os.path.join(cdir, "config.json"), "w",
              encoding="utf-8"), ensure_ascii=False, indent=2)
    make_wallpaper(os.path.join(cdir, "wallpaper.png"),
                   conf.get("wallpaper", "sky"), conf.get("wallpaper_file", ""))
    u = pwd.getpwnam(name)
    for root, dirs, files in os.walk(cdir):
        os.chown(root, u.pw_uid, u.pw_gid)
        for f in files:
            os.chown(os.path.join(root, f), u.pw_uid, u.pw_gid)
    os.makedirs("/var/lib/leoos", exist_ok=True)
    open(FLAG, "w").write("done")
    print("setup applied")

if __name__ == "__main__":
    main()

LEO_APPLYEOF
cat > "$STAGE/leo-settings.py" <<'LEO_SETEOF'
#!/usr/bin/env python3
# leo-settings — настройки LeoOs 26: жёсткая кастомизация внешнего вида
import json, os, shutil, subprocess
import tkinter as tk
from tkinter import colorchooser, filedialog

CONF_DIR = os.path.expanduser("~/.leoos")
CONF = os.path.join(CONF_DIR, "config.json")

DEFAULTS = {
    "lang": "ru", "accent": "#2AA7DF", "theme": "dark",
    "wallpaper": "sky", "wallpaper_file": "", "font_scale": 1.0,
    "cols": 5, "clock_seconds": True, "transparency": False,
}
WALL_RGB = {
    "sky":    ((64,196,255),  (13,88,140)),
    "ocean":  ((0,180,216),   (3,60,90)),
    "forest": ((56,200,125),  (15,80,60)),
    "sunset": ((255,159,64),  (140,40,80)),
    "grape":  ((168,120,255), (60,30,120)),
    "carbon": ((90,98,110),   (25,28,33)),
    "snow":   ((235,245,252), (168,205,230)),
}
ACCENTS = ["#2AA7DF", "#35C46E", "#FF8A3D", "#8A6CFF",
           "#FF5C7A", "#FFD23D", "#00B8A9", "#FFFFFF"]

def load_conf():
    c = dict(DEFAULTS)
    try:
        c.update(json.load(open(CONF, encoding="utf-8")))
    except Exception:
        pass
    return c

def save_conf(c):
    os.makedirs(CONF_DIR, exist_ok=True)
    json.dump(c, open(CONF, "w", encoding="utf-8"), ensure_ascii=False, indent=2)

def make_wallpaper(conf):
    os.makedirs(CONF_DIR, exist_ok=True)
    path = os.path.join(CONF_DIR, "wallpaper.png")
    src = conf.get("wallpaper_file", "")
    if conf.get("wallpaper") == "custom" and src and os.path.exists(src):
        shutil.copy(src, path)
        return path
    try:
        from PIL import Image, ImageDraw
    except Exception:
        return None
    top, bottom = WALL_RGB.get(conf.get("wallpaper", "sky"), WALL_RGB["sky"])
    w, h = 1920, 1080
    img = Image.new("RGB", (w, h))
    dr = ImageDraw.Draw(img)
    for y in range(h):
        t = y / (h - 1)
        dr.line([(0, y), (w, y)],
                fill=tuple(int(top[i] + (bottom[i] - top[i]) * t)
                           for i in range(3)))
    img.save(path)
    return path

class App(tk.Tk):
    def __init__(self):
        tk.Tk.__init__(self)
        self.title("Настройки LeoOs 26")
        self.geometry("600x680")
        self.configure(bg="#0E3A5D")
        self.conf = load_conf()
        self.v_theme = tk.StringVar(value=self.conf["theme"])
        self.v_scale = tk.StringVar(value=str(self.conf["font_scale"]))
        self.v_secs = tk.BooleanVar(value=self.conf["clock_seconds"])
        self.v_transp = tk.BooleanVar(value=self.conf["transparency"])
        self.v_cols = tk.IntVar(value=int(self.conf["cols"]))
        self.build()

    def build(self):
        for w in self.winfo_children():
            w.destroy()
        c = self.conf
        f = tk.Frame(self, bg="#0E3A5D")
        f.pack(fill="both", expand=True, padx=24, pady=12)
        tk.Label(f, text="Настройки LeoOs 26", font=("DejaVu Sans", 16, "bold"),
                 bg="#0E3A5D", fg=c["accent"]).pack(anchor="w", pady=(0, 4))
        tk.Label(f, text="Изменения применяются сразу — рабочий стол\nподхватит их за пару секунд.",
                 bg="#0E3A5D", fg="#BFE3F5", justify="left",
                 font=("DejaVu Sans", 9)).pack(anchor="w", pady=(0, 8))

        def lbl(text, pady=(12, 0)):
            tk.Label(f, text=text, bg="#0E3A5D", fg="white",
                     font=("DejaVu Sans", 11)).pack(anchor="w", pady=pady)

        def row():
            r = tk.Frame(f, bg="#0E3A5D"); r.pack(anchor="w", pady=4); return r

        lbl("Акцентный цвет:")
        r = row()
        for col in ACCENTS:
            tk.Button(r, bg=col, width=3, relief="flat", activebackground=col,
                      command=lambda col=col: self.set(accent=col)).pack(side="left", padx=2)
        tk.Button(r, text="Свой цвет...", bg="#134B77", fg="white",
                  relief="flat", padx=8, command=self.custom_color).pack(side="left", padx=8)

        lbl("Тема:")
        r = row()
        for val, lab in (("dark", "Тёмная"), ("light", "Светлая")):
            tk.Radiobutton(r, text=lab, value=val, variable=self.v_theme,
                           command=self.changed, bg="#0E3A5D", fg="white",
                           selectcolor="#134B77",
                           activebackground="#0E3A5D").pack(side="left", padx=6)

        lbl("Обои:")
        r = row()
        for key, (top, bottom) in WALL_RGB.items():
            mid = "#%02x%02x%02x" % tuple((top[i] + bottom[i]) // 2 for i in range(3))
            tk.Button(r, bg=mid, width=4, relief="flat", activebackground=mid,
                      command=lambda key=key: self.set(wallpaper=key,
                                                       wallpaper_file="")
                      ).pack(side="left", padx=2)
        tk.Button(r, text="Своя картинка...", bg="#134B77", fg="white",
                  relief="flat", padx=8, command=self.custom_img).pack(side="left", padx=8)

        lbl("Размер текста:")
        r = row()
        for val, lab in (("0.85", "Мелкий"), ("1.0", "Обычный"), ("1.2", "Крупный")):
            tk.Radiobutton(r, text=lab, value=val, variable=self.v_scale,
                           command=self.changed, bg="#0E3A5D", fg="white",
                           selectcolor="#134B77",
                           activebackground="#0E3A5D").pack(side="left", padx=6)

        lbl("Колонок в меню приложений:")
        r = row()
        for n in (3, 4, 5, 6, 7):
            tk.Radiobutton(r, text=str(n), value=n, variable=self.v_cols,
                           command=self.changed, bg="#0E3A5D", fg="white",
                           selectcolor="#134B77",
                           activebackground="#0E3A5D").pack(side="left", padx=4)

        tk.Checkbutton(f, text="Показывать секунды в часах", variable=self.v_secs,
                       command=self.changed, bg="#0E3A5D", fg="white",
                       selectcolor="#134B77", activebackground="#0E3A5D"
                       ).pack(anchor="w", pady=(14, 0))
        tk.Checkbutton(f, text="Полупрозрачные эффекты", variable=self.v_transp,
                       command=self.changed, bg="#0E3A5D", fg="white",
                       selectcolor="#134B77", activebackground="#0E3A5D"
                       ).pack(anchor="w", pady=2)

        r = row()
        tk.Button(r, text="Обновить систему", bg="#134B77", fg="white",
                  relief="flat", padx=10, command=self.run_update).pack(side="left", pady=(16, 0))
        tk.Button(r, text="Сменить мой пароль", bg="#134B77", fg="white",
                  relief="flat", padx=10, command=self.run_passwd).pack(side="left", padx=8, pady=(16, 0))

    def set(self, **kw):
        self.conf.update(kw)
        self.changed()

    def custom_color(self):
        c = colorchooser.askcolor(color=self.conf.get("accent", "#2AA7DF"),
                                  title="Акцентный цвет")
        if c and c[1]:
            self.set(accent=c[1])

    def custom_img(self):
        p = filedialog.askopenfilename(
            title="Обои",
            filetypes=[("Images", "*.png *.jpg *.jpeg *.bmp")])
        if p:
            self.set(wallpaper="custom", wallpaper_file=p)

    def changed(self, *a):
        self.conf["theme"] = self.v_theme.get()
        self.conf["font_scale"] = float(self.v_scale.get())
        self.conf["clock_seconds"] = bool(self.v_secs.get())
        self.conf["transparency"] = bool(self.v_transp.get())
        self.conf["cols"] = int(self.v_cols.get())
        save_conf(self.conf)
        p = make_wallpaper(self.conf)
        if p:
            subprocess.Popen(["feh", "--bg-scale", p])
        self.build()

    def run_update(self):
        subprocess.Popen(["xterm", "-e", "bash", "-c",
                          "sudo leo-update; echo; echo Готово; read x"])

    def run_passwd(self):
        subprocess.Popen(["xterm", "-e", "passwd"])

if __name__ == "__main__":
    App().mainloop()

LEO_SETEOF

cat > "$STAGE/leo-update" <<'LEO_UPDEOF'
#!/bin/bash
# leo-update — обновление LeoOs 26
#   leo-update              — обновить систему (нужен sudo)
#   sudo leo-update app <имя> — установить новое приложение
#   Пример: sudo leo-update app gimp
set -e
if [ "$(id -u)" != 0 ]; then
  echo "Запустите с sudo: sudo leo-update"
  exit 1
fi
case "${1:-sys}" in
  sys)
    echo ">>> Проверяю обновления LeoOs 26..."
    apt-get update
    apt-get -y upgrade
    echo ">>> Готово. Перезагрузка нужна только если обновилось ядро."
    ;;
  app)
    [ -n "${2:-}" ] || { echo "Использование: sudo leo-update app <имя-пакета>"; exit 1; }
    apt-get install -y "${@:2}"
    echo ">>> Установлено. Приложение появится в меню LeoOs."
    ;;
  *)
    echo "Использование: sudo leo-update [sys | app <пакет>]"
    ;;
esac
LEO_UPDEOF

cat > "$STAGE/leo-install-system" <<'LEO_INSTEOF'
#!/bin/bash
# leo-install-system — установка LeoOs 26 на жёсткий диск (HDD или SSD)
# ВНИМАНИЕ: выбранный диск будет ПОЛНОСТЬЮ очищен!
set -e

if [ "$(id -u)" != 0 ]; then
  echo "Запустите с sudo: sudo leo-install-system"
  exit 1
fi

echo "Доступные диски:"
lsblk -d -o NAME,SIZE,TYPE,MODEL 2>/dev/null | grep -v loop
echo
read -r -p "Введите диск для установки (например /dev/sda или /dev/nvme0n1): " RAW
DISK=$(echo "$RAW" | sed 's/[0-9]*$//' | sed 's/p$//')
[ -b "$DISK" ] || { echo "Диск не найден"; exit 1; }
case "$DISK" in
  *nvme*|*mmcblk*) P1="${DISK}p1"; P2="${DISK}p2" ;;
  *)               P1="${DISK}1";  P2="${DISK}2"  ;;
esac

echo
echo "!!! ВСЕ ДАННЫЕ НА $DISK БУДУТ УНИЧТОЖЕНЫ !!!"
read -r -p "Введите YES для продолжения: " OK
[ "$OK" = "YES" ] || { echo "Отменено"; exit 0; }

if [ -d /sys/firmware/efi ]; then
  echo "Режим: UEFI"
  ESP="$P1"; ROOT="$P2"
  parted -s "$DISK" mklabel gpt \
    mkpart ESP fat32 1MiB 513MiB set 1 esp on \
    mkpart ROOT ext4 513MiB 100%
  mkfs.vfat -F32 "$ESP"
  mkfs.ext4 -F "$ROOT"
else
  echo "Режим: BIOS"
  ESP=""; ROOT="$P1"
  parted -s "$DISK" mklabel msdos mkpart primary ext4 1MiB 100%
  parted -s "$DISK" set 1 boot on
  mkfs.ext4 -F "$ROOT"
fi

mount "$ROOT" /mnt
mkdir -p /mnt/boot/efi
[ -n "$ESP" ] && mount "$ESP" /mnt/boot/efi

echo "Копирую систему на диск (5-15 минут)..."
rsync -aAXH --info=progress2 \
  --exclude=/proc/* --exclude=/sys/* --exclude=/dev/* \
  --exclude=/run/* --exclude=/tmp/* --exclude=/mnt/* \
  --exclude=/media/* --exclude=/cdrom/* --exclude=/casper/* \
  --exclude=/boot/efi/* --exclude=/var/cache/apt/archives/*.deb \
  / /mnt/
mkdir -p /mnt/proc /mnt/sys /mnt/dev /mnt/run /mnt/tmp
for fs in dev proc sys; do mount --bind "/$fs" "/mnt/$fs"; done

# На установленной системе мастер первичной настройки запустится заново
rm -f /mnt/var/lib/leoos/first-setup-done

ROOT_UUID=$(blkid -s UUID -o value "$ROOT")
{
  echo "UUID=$ROOT_UUID / ext4 errors=remount-ro 0 1"
  if [ -n "$ESP" ]; then
    ESP_UUID=$(blkid -s UUID -o value "$ESP")
    echo "UUID=$ESP_UUID /boot/efi vfat umask=0077 0 1"
  fi
} > /mnt/etc/fstab

export DISK ESP
chroot /mnt /bin/bash <<CHROOT
set -e
if [ -n "\$ESP" ]; then
  grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=LeoOs
else
  grub-install "$DISK"
fi
update-grub
CHROOT

umount -l /mnt/dev /mnt/proc /mnt/sys 2>/dev/null || true
[ -n "$ESP" ] && umount /mnt/boot/efi 2>/dev/null || true
umount /mnt

echo
echo "Готово! LeoOs 26 установлена на $DISK."
echo "При первой загрузке откроется мастер первичной настройки —"
echo "создайте там свой аккаунт, вы станете главным администратором."
LEO_INSTEOF


log "Настраиваю LeoOs 26 внутри системы"
cat > "$ROOTFS/chroot-setup.sh" <<'LEO_CHROOTEOF'
#!/bin/bash
# Настройка LeoOs 26 внутри chroot
set -e
export DEBIAN_FRONTEND=noninteractive
export HOME=/root

echo 'deb http://archive.ubuntu.com/ubuntu noble main universe' > /etc/apt/sources.list
apt-get update

# Минимум пакетов — для слабых ПК: ничего лишнего
apt-get install -y --no-install-recommends \
  linux-image-virtual casper sudo network-manager wpasupplicant \
  xserver-xorg xinit openbox xterm pcmanfm leafpad feh \
  python3 python3-tk python3-pil fonts-dejavu-core dbus-x11 locales console-setup \
  grub-efi-amd64 grub-pc-bin efibootmgr rsync nano parted dosfstools squashfs-tools

update-initramfs -u

echo leoos > /etc/hostname
cat > /etc/os-release <<EOF
NAME="LeoOs"
VERSION="26"
PRETTY_NAME="LeoOs 26"
ID=leoos
EOF

# Пользователь leo (пароль leo) — мастер первичной настройки даст
# возможность создать свой аккаунт главного администратора
useradd -m -s /bin/bash leo 2>/dev/null || true
echo 'root:leo' | chpasswd
echo 'leo:leo' | chpasswd
usermod -aG sudo,adm,audio,video leo

# --- Файлы LeoOs ---
mkdir -p /opt/leoos
cp /chroot/leo-shell.py /opt/leoos/leo-shell.py
cp /chroot/leo-firstsetup.py /opt/leoos/leo-firstsetup.py
cp /chroot/leo-apply-setup.py /opt/leoos/leo-apply-setup.py
cp /chroot/leo-settings.py /opt/leoos/leo-settings.py
cp /chroot/logo.png /opt/leoos/logo.png
chmod +x /opt/leoos/*.py

cat > /usr/share/applications/leo-settings.desktop <<EOF
[Desktop Entry]
Name=Настройки LeoOs
Exec=python3 /opt/leoos/leo-settings.py
Type=Application
Categories=Utility;
EOF

# Мастер настройки применяет свои действия через leo-apply-setup (sudo без пароля)
cat > /etc/sudoers.d/90-leo-firstsetup <<EOF
leo ALL=(root) NOPASSWD: /usr/bin/python3 /opt/leoos/leo-apply-setup.py
EOF
chmod 440 /etc/sudoers.d/90-leo-firstsetup

# Скелет для всех новых пользователей
cat > /etc/skel/.xinitrc <<'EOF'
#!/bin/sh
xsetroot -solid "#0E3A5D"
if [ -f "$HOME/.leoos/wallpaper.png" ]; then
  feh --bg-scale "$HOME/.leoos/wallpaper.png"
else
  feh --bg-scale /opt/leoos/logo.png
fi &
openbox &
python3 /opt/leoos/leo-shell.py
EOF
chmod +x /etc/skel/.xinitrc

cat > /etc/skel/.bash_profile <<'EOF'
if [ -z "$DISPLAY" ] && [ "$(tty)" = "/dev/tty1" ]; then
  startx
fi
EOF

# leo мог быть создан раньше скелета — скопируем вручную
cp /etc/skel/.xinitrc /etc/skel/.bash_profile /home/leo/ 2>/dev/null || true
chown -R leo:leo /home/leo

# Автовход leo в первую консоль (мастер может заменить на ваш аккаунт)
mkdir -p /etc/systemd/system/getty@tty1.service.d
cat > /etc/systemd/system/getty@tty1.service.d/autologin.conf <<EOF
[Service]
ExecStart=
ExecStart=-/sbin/agetty -o '-p -- leo' --noclear %I \$TERM
EOF

# Скрипты обновления и установки
cp /chroot/leo-update /usr/local/bin/leo-update
cp /chroot/leo-install-system /usr/local/bin/leo-install-system
chmod +x /usr/local/bin/leo-update /usr/local/bin/leo-install-system

# Папка флага первого запуска — доступна пользователю
mkdir -p /var/lib/leoos
chmod 777 /var/lib/leoos

# Для слабых ПК: отключаем фоновые задачи apt, чтобы HDD не дёргались
systemctl mask apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

apt-get clean
rm -f /chroot-setup.sh
rm -rf /chroot

LEO_CHROOTEOF
chroot "$ROOTFS" bash /chroot-setup.sh
cleanup

log "Сжимаю систему"
rm -rf "$ISO_DIR"
mkdir -p "$ISO_DIR/casper" "$ISO_DIR/boot/grub"
KERNEL=$(ls "$ROOTFS/boot/vmlinuz-"* | sort -V | tail -1)
INITRD=$(ls "$ROOTFS/boot/initrd.img-"* | sort -V | tail -1)
cp "$KERNEL" "$ISO_DIR/casper/vmlinuz"
cp "$INITRD" "$ISO_DIR/casper/initrd"
mksquashfs "$ROOTFS" "$ISO_DIR/casper/filesystem.squashfs" \
  -comp zstd -Xcompression-level 9 -noappend -one-file-system -no-recovery

cp "$STAGE/grub-logo.png" "$ISO_DIR/boot/grub/background.png"
cat > "$ISO_DIR/boot/grub/grub.cfg" <<'LEO_GRUBEOF'
set timeout=3
insmod all_video
insmod png
if background_image /boot/grub/background.png; then
  set color_normal=white/black
fi
menuentry "LeoOs 26" {
  linux /casper/vmlinuz boot=casper username=leo autologin quiet splash ---
  initrd /casper/initrd
}
menuentry "LeoOs 26 (безопасный режим, без автовхода)" {
  linux /casper/vmlinuz boot=casper username=leo ---
  initrd /casper/initrd
}
LEO_GRUBEOF

log "Собираю ISO-образ"
grub-mkrescue -o "$OUT_ISO" "$ISO_DIR" -- -volid LEOOS26

log "Готово! Образ: $OUT_ISO"
echo "Размер: $(du -h "$OUT_ISO" | cut -f1)"
echo
echo "Дальше:"
echo "  * Виртуалка: подключите leoos-26.iso к новой пустой VM и запустите."
echo "  * Реальный ПК: запишите ISO на флешку (Rufus / balenaEtcher),"
echo "    загрузитесь с неё, откройте Терминал и выполните:"
echo "    sudo leo-install-system"
echo
echo "При первом запуске откроется мастер первичной настройки:"
echo "язык, раскладка, часовой пояс, ВАШ аккаунт главного администратора"
echo "и кастомизация внешнего вида."

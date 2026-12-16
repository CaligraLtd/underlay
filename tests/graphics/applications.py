"""Run actual applications in the disposable guest."""
import json
import random
import shlex
from pathlib import Path
import struct
import time


def measure(args, guest, conn, rows, packet, now, wayland):
    user = ('runuser -u "$(id -nu 1000)" -- env XDG_RUNTIME_DIR=/run/user/1000 '
            f'WAYLAND_DISPLAY={wayland} GDK_BACKEND=wayland MOZ_ENABLE_WAYLAND=1 ')
    conn.sendall(packet(2, struct.pack('<IHHIHHIHHI', 1, 3, 0, 10000, 3, 1, 10000, 0, 0, 0)))
    if args.app == 'browser':
        page = Path(__file__).with_name('scroll.html').read_text()
        script = Path(__file__).with_name('browser.py').read_text()
        (args.out / 'motion.txt').write_text(str(args.motion))
        rows.append(['launch', now()])
        result = guest(user + f"python3 - {args.motion} <<'END'\npage = {page!r}\n{script}\nEND")
        rows.append(['returned', now()])
        info = json.loads(result.stdout)
        ticks = info.pop('times')
        (args.out / 'browser.json').write_text(json.dumps(info))
        (args.out / 'ticks.txt').write_text(''.join(f'{round(t * 1e6)}\n' for t in ticks))
        return
    return editor(args, guest, user, conn, rows, packet, now)


def editor(args, guest, user, conn, rows, packet, now):
    script = Path(__file__).with_name('editor.py').read_text()
    result = guest(user + "python3 - <<'END'\n" + script + "\nEND")
    (args.out / 'editor.txt').write_text(result.stdout)
    doc = shlex.quote(json.loads(result.stdout)['document'])

    def key(code, value):
        conn.sendall(packet(2, struct.pack('<IHHIHHI', 0, 1, code, value, 0, 0, 0)))

    def tap(code):
        key(code, 1)
        key(code, 0)

    time.sleep(3)
    # Claim focus explicitly even when a desktop has a welcome window.
    for value in (1, 0):
        conn.sendall(packet(2, struct.pack('<IHHIHHI', 1, 1, 272, value, 0, 0, 0)))
    time.sleep(.2)
    # Terminal emulators may initially give Vim an 80-by-24 PTY and
    # expand it afterwards. Recenter the edited line at the final size.
    for code in (1, 3, 5, 11):  # Escape, 240
        tap(code)
    key(42, 1)
    tap(34)  # G
    key(42, 0)
    for code in (11, 44, 44, 23):  # 0, z, z, i
        tap(code)
        time.sleep(.08)
    time.sleep(.4)
    # The first edit can hide a software cursor or change terminal hints.
    # Calibrate both states after that transition.
    tap(45)
    time.sleep(.25)
    tap(14)
    time.sleep(.25)
    rng = random.Random(37)
    original = next(row[5] for row in reversed(rows) if row[0] == 'vsync')
    states = [None, original]
    for i in range(88):
        time.sleep(rng.uniform(.06, .105))
        code = 45 if i % 2 == 0 else 14  # X or Backspace
        start = len(rows)
        rows.append(['edit', now(), code, i])
        tap(code)
        until = time.monotonic() + 2
        while time.monotonic() < until:
            if len(rows) <= start:
                time.sleep(.001)
                continue
            row = rows[start]
            start += 1
            if row[0] != 'vsync' or row[5] == states[1 - i % 2]:
                continue
            if states[i % 2] is None:
                states[i % 2] = row[5]
            if states[i % 2] == row[5]:
                rows.append(['edited', now(), row[4], row[6], i, row[5]])
                break
        else:
            raise TimeoutError(f'No matching text after edit {i}, expected {states}')

    # Prove a real edit took place in the intended editor, independent
    # of terminal colors, the desktop's animations or the caret blink.
    tap(45)
    tap(1)
    key(42, 1)
    tap(44)
    tap(44)
    key(42, 0)
    check = guest(f"""for i in $(seq 1 30); do
        sed -n '240p' {doc} | grep -q '^x0239 ' && exit 0
        sleep .1
    done
    exit 1""", False)
    if check.returncode:
        raise RuntimeError('Editor did not save the expected test line')
    rows.append(['verified', now()])

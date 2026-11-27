"""Drive the poorha interface in a pty and print the rendered screens (needs: pip install pyte).
usage: tui_drive.py [-s ROWSxCOLS] <command> <steps...>
a step: a key name (DOWN UP ENTER TAB ESC LEFT RIGHT SPACE), a literal key ('r', 'A'),
'txt:hello', 'wait:2', 'click:COL,ROW' (left click), 'snap' (print the screen)."""
import os, pty, sys, time, select, pyte, fcntl, termios, struct
args = sys.argv[1:]
R, C = 30, 100
if args[0] == "-s":
    R, C = map(int, args[1].split("x")); args = args[2:]
cmd, steps = args[0], args[1:]
scr = pyte.Screen(C, R); st = pyte.ByteStream(scr)
pid, fd = pty.fork()
if pid == 0:
    os.environ.update(TERM="xterm-256color", COLUMNS=str(C), LINES=str(R))
    os.execvp("bash", ["bash", "-c", f"stty rows {R} cols {C}; exec {cmd}"])
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", R, C, 0, 0))
def pump(t=0.6):
    end = time.time() + t
    while time.time() < end:
        r, _, _ = select.select([fd], [], [], 0.05)
        if r:
            try: st.feed(os.read(fd, 65536))
            except OSError: return
KEYS = dict(DOWN=b"\x1b[B", UP=b"\x1b[A", RIGHT=b"\x1b[C", LEFT=b"\x1b[D", ENTER=b"\r", TAB=b"\t", ESC=b"\x1b", SPACE=b" ", BS=b"\x7f")
def snap():
    print("+" + "-" * C + "+")
    for line in scr.display: print("|" + line + "|")
    print("+" + "-" * C + "+")
pump(2.0)
for s in steps:
    if s == "snap": snap()
    elif s.startswith("wait:"): pump(float(s[5:]))
    elif s.startswith("click:"):
        x, y = s[6:].split(","); os.write(fd, f"\x1b[<0;{x};{y}M\x1b[<0;{x};{y}m".encode()); pump(0.6)
    elif s.startswith("txt:"): os.write(fd, s[4:].encode()); pump(0.4)
    else: os.write(fd, KEYS.get(s, s.encode())); pump(0.6)
try:
    os.write(fd, b"\x1b"); pump(0.3); os.write(fd, b"q"); pump(0.4); os.write(fd, b"y"); pump(0.4)
except OSError:
    pass

"""Start a real terminal editor on a temporary document inside the test VM."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

terminal = next(name for name in ('kitty', 'konsole', 'gnome-terminal') if shutil.which(name))
options = {
    'kitty': ['--start-as=fullscreen'],
    'konsole': ['--separate', '--fullscreen', '-e'],
    'gnome-terminal': ['--full-screen', '--'],
}
editor = shutil.which('vim') or shutil.which('vi')
folder = Path(tempfile.mkdtemp(dir=os.environ['XDG_RUNTIME_DIR']))
doc = folder / 'timings.txt'
doc.write_text(''.join(f'{i:04d} ' + 'The display clock records the next refresh. ' * 3 + '\n'
                       for i in range(500)))
# Place a long line in the middle of the viewport. An edit at column one
# shifts the text well to the right of the caret and its blink animation.
# Wait for the terminal's final fullscreen size before Vim reads the PTY.
cmd = [terminal, *options[terminal], 'sh', '-c', 'sleep 1; exec "$@"', 'editor', editor, '-Nu', 'NONE', '-i', 'NONE', '-n',
       '-c', 'set nowrap nonumber noshowmode laststatus=0 backspace=start',
       '-c', 'normal! 240Gzz', '-c', 'startinsert', str(doc)]
subprocess.run(['systemd-run', '--user', '--quiet', '--collect',
                '--setenv=WAYLAND_DISPLAY=' + os.environ['WAYLAND_DISPLAY'], *cmd], check=True)
print(json.dumps(dict(terminal=terminal, editor=editor, document=str(doc))))

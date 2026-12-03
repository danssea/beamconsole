"""Checks that РАЗРЕШИТЬ_СЕТЬ.bat is a batch file cmd.exe can actually parse."""
import importlib.util
import io
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# load build.py by path: the build/ output folder would shadow it as a package
_spec = importlib.util.spec_from_file_location('bc_build', os.path.join(ROOT, 'build.py'))
build = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(build)

BAT = os.path.join(build.ROOT, build.BAT_NAME)

fails = []


def ok(cond, label, extra=''):
    print(('  OK   ' if cond else '  FAIL ') + label + (('  <- ' + str(extra)) if extra else ''))
    if not cond:
        fails.append(label)


print('--- byte level ---')
raw = open(BAT, 'rb').read()
ok(raw.count(b'\n') == raw.count(b'\r\n'), 'every LF is part of a CRLF',
   'LF=%d CRLF=%d' % (raw.count(b'\n'), raw.count(b'\r\n')))
ok(not raw.startswith(b'\xef\xbb\xbf'), 'no UTF-8 BOM')
ok(all(b != 0x0d or raw[i + 1:i + 2] == b'\n' for i, b in enumerate(raw) if b == 0x0d),
   'no stray CR')
try:
    raw.decode('cp866')
    ok(True, 'decodes cleanly as cp866')
except UnicodeDecodeError as e:
    ok(False, 'decodes cleanly as cp866', e)
ok(raw.decode('cp866').count('Разрешаю') == 1, 'russian text survived as cp866')
ok(not any(b > 127 for b in raw.split(b'\r\n')[1]), 'chcp line is ascii')


def run(path):
    p = subprocess.run(['cmd', '/c', path], capture_output=True, timeout=60)
    return p.stdout.decode('cp866', errors='replace'), p.returncode


print('--- branch: not admin (the real file, as it behaves right now) ---')
out, rc = run(BAT)
print(out)
ok('НУЖНЫ ПРАВА АДМИНИСТРАТОРА' in out, 'admin notice printed')
ok('is not recognized' not in out, 'nothing was executed as a bogus command')
ok('Запуск от имени администратора' in out, 'russian instructions readable')
ok(rc == 1, 'exit code 1', rc)

def stub_bat(netsh_rc, bypass_admin=True):
    """Rebuild the bat with netsh stubbed out.

    Note: 'echo' does not reset errorlevel, so every stub must set it
    explicitly with 'cmd /c exit N' - otherwise the failure from the
    'net session' admin probe leaks into the next 'if errorlevel' check.
    """
    out = []
    for line in build.BAT_LINES:
        s = line.strip()
        if s == 'if errorlevel 1 goto noadmin' and bypass_admin:
            out.append('cmd /c exit 0')
        elif line.startswith('netsh advfirewall firewall delete'):
            out.append('cmd /c exit 0')
        elif line.startswith('netsh advfirewall firewall add'):
            out.append('echo [stub] ' + ' '.join(line.split()[:5]))
            out.append('cmd /c exit %d' % netsh_rc)
        elif line.startswith('netsh advfirewall firewall show'):
            out.append('cmd /c exit %d' % netsh_rc)
        else:
            out.append(line)
    path = os.path.join(build.ROOT, '_stub.bat')
    with open(path, 'wb') as f:
        f.write(('\r\n'.join(out) + '\r\n').encode('cp866'))
    return path


print('--- branch: admin + netsh success (stubbed netsh) ---')
tmp = stub_bat(0)
out2, rc2 = run(tmp)
print(out2)
ok('ГОТОВО. Сеть разрешена.' in out2, 'success notice printed')
ok('beamconsole-address.txt' in out2, 'address file path printed')
ok('is not recognized' not in out2, 'success branch parses cleanly')
ok(rc2 == 0, 'exit code 0', rc2)
os.remove(tmp)

print('--- branch: admin + netsh failure ---')
tmp = stub_bat(1)
out3, rc3 = run(tmp)
print(out3)
ok('НЕ ПОЛУЧИЛОСЬ' in out3, 'failure notice printed')
ok('Пришли мне этот текст целиком' in out3, 'asks for the error text')
ok('is not recognized' not in out3, 'failure branch parses cleanly')
ok(rc3 == 2, 'exit code 2', rc3)
os.remove(tmp)

print()
if fails:
    print('FAILED %d check(s): %s' % (len(fails), fails))
    sys.exit(1)
print('ALL BAT CHECKS PASSED')

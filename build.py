#!/usr/bin/env python3
"""
Builds beamconsole.zip.

Takes ui/console.html, embeds it into src/beamconsole.lua as a Lua long string,
and packs the mod into F:\\beanmg\\current\\mods\\beamconsole.zip.

Run:  python build.py
"""
import io
import os
import sys
import zipfile

ROOT      = os.path.dirname(os.path.abspath(__file__))
UI_FILE   = os.path.join(ROOT, 'ui', 'console.html')
LUA_SRC   = os.path.join(ROOT, 'src', 'beamconsole.lua')
SCRIPT    = os.path.join(ROOT, 'src', 'modScript.lua')
MODINFO   = os.path.join(ROOT, 'src', 'mod_info', 'beamconsole', 'info.json')

BUILD_DIR = os.path.join(ROOT, 'build')
OUT_ZIP   = r'F:\beanmg\current\mods\beamconsole.zip'
OUT_LUA   = os.path.join(BUILD_DIR, 'beamconsole.lua')

PLACEHOLDER = '--@@UI@@--'
LONG_OPEN   = '[==['
LONG_CLOSE  = ']==]'

# --- the firewall helper ---
# cmd.exe is picky: it needs CRLF line endings and a single-byte encoding it can
# parse.  UTF-8 Russian text with LF endings gets shredded into bogus commands
# ('onsole' is not recognized...).  CP866 + CRLF is the combo that works.
BAT_NAME    = 'РАЗРЕШИТЬ_СЕТЬ.bat'
BAT_ENCODING = 'cp866'
GAME_EXE    = r'F:\BeamNG.drive\Bin64\BeamNG.drive.x64.exe'
HTTP_PORT   = 8099

README_SRC = os.path.join(ROOT, 'КАК_ЗАПУСКАТЬ.txt')
README_DST = os.path.join(os.path.dirname(OUT_ZIP), 'ЧИТАЙ_МЕНЯ beam console.txt')

BAT_LINES = [
    '@echo off',
    'chcp 866 >nul',
    'title Beam Console - разрешение сети',
    '',
    'net session >nul 2>&1',
    'if errorlevel 1 goto noadmin',
    '',
    'echo.',
    'echo  Разрешаю игре принимать подключения с планшета...',
    'echo.',
    '',
    'netsh advfirewall firewall delete rule name="Beam Console" >nul 2>&1',
    'netsh advfirewall firewall delete rule name="Beam Console port" >nul 2>&1',
    '',
    'netsh advfirewall firewall add rule name="Beam Console" dir=in action=allow'
    ' program="%s" enable=yes profile=any protocol=any' % GAME_EXE,
    'if errorlevel 1 goto failed',
    '',
    'netsh advfirewall firewall add rule name="Beam Console port" dir=in action=allow'
    ' protocol=TCP localport=%d enable=yes profile=any' % HTTP_PORT,
    'if errorlevel 1 goto failed',
    '',
    'netsh advfirewall firewall show rule name="Beam Console" >nul 2>&1',
    'if errorlevel 1 goto failed',
    'netsh advfirewall firewall show rule name="Beam Console port" >nul 2>&1',
    'if errorlevel 1 goto failed',
    '',
    'echo.',
    'echo  ============================================================',
    'echo   ГОТОВО. Сеть разрешена.',
    'echo  ============================================================',
    'echo.',
    'echo  Это нужно было сделать один раз. Больше запускать не придётся.',
    'echo.',
    'echo  Теперь открывай игру. Адрес для планшета появится в файле',
    'echo.',
    'echo      F:\\beanmg\\current\\beamconsole-address.txt',
    'echo.',
    'echo  и ещё раз в консоли игры - клавиша ~ .',
    'echo.',
    'pause',
    'exit /b 0',
    '',
    ':failed',
    'echo.',
    'echo  ============================================================',
    'echo   НЕ ПОЛУЧИЛОСЬ',
    'echo  ============================================================',
    'echo.',
    'echo  Вот что ответила Windows:',
    'echo.',
    'netsh advfirewall firewall show rule name="Beam Console"',
    'echo.',
    'echo  Пришли мне этот текст целиком.',
    'echo.',
    'pause',
    'exit /b 2',
    '',
    ':noadmin',
    'echo.',
    'echo  ============================================================',
    'echo   НУЖНЫ ПРАВА АДМИНИСТРАТОРА',
    'echo  ============================================================',
    'echo.',
    'echo   1. Закрой это окно.',
    'echo   2. Нажми на файл РАЗРЕШИТЬ_СЕТЬ.bat ПРАВОЙ кнопкой мыши.',
    'echo   3. Выбери "Запуск от имени администратора".',
    'echo.',
    'pause',
    'exit /b 1',
]


def write_bat():
    """Emit РАЗРЕШИТЬ_СЕТЬ.bat as CP866 + CRLF, in both the project and mods folder."""
    data = ('\r\n'.join(BAT_LINES) + '\r\n').encode(BAT_ENCODING)
    paths = [os.path.join(ROOT, BAT_NAME), os.path.join(os.path.dirname(OUT_ZIP), BAT_NAME)]
    for p in paths:
        with open(p, 'wb') as f:
            f.write(data)
    return paths


def copy_readme():
    """Ship the Russian readme as UTF-8-with-BOM + CRLF so Notepad always reads it right."""
    with io.open(README_SRC, 'r', encoding='utf-8') as f:
        text = f.read().replace('\r\n', '\n').replace('\n', '\r\n')
    with open(README_DST, 'wb') as f:
        f.write(b'\xef\xbb\xbf' + text.encode('utf-8'))
    return README_DST


def fail(msg):
    print('BUILD FAILED: ' + msg)
    sys.exit(1)


def read(path):
    with io.open(path, 'r', encoding='utf-8') as f:
        return f.read()


def main():
    ui = read(UI_FILE)
    lua = read(LUA_SRC)

    # --- safety: the UI must survive being dropped into a Lua long string ---
    if LONG_CLOSE in ui:
        fail('ui/console.html contains "]==]" - it would terminate the Lua long string early')
    if PLACEHOLDER not in lua:
        fail('placeholder %s not found in %s' % (PLACEHOLDER, LUA_SRC))

    # the UI must never be able to close the string via a nested opener either
    if ui.count(LONG_OPEN) != ui.count(LONG_CLOSE):
        fail('unbalanced long-bracket tokens in the UI')

    embedded = 'local UI_HTML = ' + LONG_OPEN + '\n' + ui + '\n' + LONG_CLOSE
    out = lua.replace(PLACEHOLDER, embedded, 1)

    if not os.path.isdir(BUILD_DIR):
        os.makedirs(BUILD_DIR)
    with io.open(OUT_LUA, 'w', encoding='utf-8', newline='\n') as f:
        f.write(out)

    # --- pack the mod ---
    mods_dir = os.path.dirname(OUT_ZIP)
    if not os.path.isdir(mods_dir):
        fail('mods folder not found: ' + mods_dir)

    entries = [
        # NOT 'scripts/modScript.lua'. Every mod that ships that exact path
        # shares one entry in BeamNG's merged virtual filesystem, so the mods
        # shadow each other and only one modScript ever runs. A subfolder keeps
        # the path unique while findFiles(-1) still recurses into it.
        ('scripts/beamconsole/modScript.lua',   read(SCRIPT)),
        ('lua/ge/extensions/beamconsole.lua',  out),
        ('mod_info/beamconsole/info.json',     read(MODINFO)),
    ]

    with zipfile.ZipFile(OUT_ZIP, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for name, text in entries:
            z.writestr(name, text.encode('utf-8'))
        bad = z.testzip()
        if bad is not None:
            fail('zip is corrupt at ' + bad)

    print('lua  -> %s  (%.1f KB)' % (OUT_LUA, len(out) / 1024.0))
    for name, text in entries:
        print('  + %-38s %6.1f KB' % (name, len(text.encode('utf-8')) / 1024.0))
    print('zip  -> %s  (%.1f KB)' % (OUT_ZIP, os.path.getsize(OUT_ZIP) / 1024.0))

    for p in write_bat():
        print('bat  -> %s  (%d bytes, %s + CRLF)'
              % (p, os.path.getsize(p), BAT_ENCODING))
    print('doc  -> %s  (utf-8 BOM + CRLF)' % copy_readme())


if __name__ == '__main__':
    main()

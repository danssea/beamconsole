#!/usr/bin/env python3
"""
Checks the built mod without launching the game.

1. parses lua/ge/extensions/beamconsole.lua  (catches syntax errors)
2. reconstructs COLLECT_CMD - the line of *vehicle* Lua that gets queued into
   the car - and parses that too. It is a plain string in the extension, so a
   typo there would only ever show up as silence in game.
3. sanity-checks the embedded UI (balanced tags, no stray long-bracket)
4. verifies every BeamNG action name used by the UI really exists in the
   game's action table

Run:  python verify.py
"""
import io
import os
import re
import sys
import json
import zipfile

from luaparser import ast

ROOT    = os.path.dirname(os.path.abspath(__file__))
LUA     = os.path.join(ROOT, 'build', 'beamconsole.lua')
UI      = os.path.join(ROOT, 'ui', 'console.html')
ZIP     = r'F:\beanmg\current\mods\beamconsole.zip'
ACTIONS = r'F:\BeamNG.drive\lua\ge\extensions\core\input\actions'

problems = []
notes = []


def read(p):
    with io.open(p, 'r', encoding='utf-8') as f:
        return f.read()


def check_lua(path, label, text):
    try:
        ast.parse(text)
        notes.append('OK   %s parses (%d lines)' % (label, text.count('\n') + 1))
        return True
    except Exception as e:
        problems.append('%s does not parse: %s' % (label, str(e).split('\n')[0]))
        return False


def collect_vehicle_cmd(lua):
    """pull the string pieces out of the COLLECT_CMD table.concat and join them"""
    m = re.search(r'local COLLECT_CMD = table\.concat\(\{(.*?)\n\}, \' \'\)', lua, re.S)
    if not m:
        problems.append('COLLECT_CMD block not found')
        return None
    body = m.group(1)
    parts = re.findall(r"'((?:[^'\\]|\\.)*)'|\"((?:[^\"\\]|\\.)*)\"", body)
    out = []
    for a, b in parts:
        out.append(a if a else b)
    return ' '.join(out)


def known_actions():
    names = set()
    for fn in os.listdir(ACTIONS):
        if not fn.endswith('.json'):
            continue
        raw = read(os.path.join(ACTIONS, fn))
        raw = re.sub(r'^\s*//.*$', '', raw, flags=re.M)          # the files use // comments
        raw = re.sub(r',(\s*[}\]])', r'\1', raw)                 # ...and trailing commas
        try:
            d = json.loads(raw)
        except Exception as e:
            notes.append('WARN could not parse %s (%s)' % (fn, e))
            continue
        names.update(d.keys())
    return names


def main():
    lua = read(LUA)
    check_lua(LUA, 'extension (GE lua)', lua)

    cmd = collect_vehicle_cmd(lua)
    if cmd:
        check_lua('<COLLECT_CMD>', 'vehicle lua command', cmd)
        notes.append('     vehicle command: %d chars' % len(cmd))

    # --- embedded UI ---
    ui = read(UI)
    if ']==]' in ui:
        problems.append('UI contains ]==] - would break the Lua long string')
    if ui.count('<!--') != ui.count('-->'):
        problems.append('UI has unbalanced HTML comments')
    for tag in ('html', 'head', 'body', 'script', 'style'):
        o = len(re.findall(r'<' + tag + r'[\s>]', ui))
        c = len(re.findall(r'</' + tag + r'>', ui))
        if o != c:
            problems.append('UI <%s> unbalanced: %d open / %d close' % (tag, o, c))
    if ui.count('{') != ui.count('}'):
        problems.append('UI braces unbalanced: %d { vs %d }' % (ui.count('{'), ui.count('}')))
    if ui.count('(') != ui.count(')'):
        problems.append('UI parens unbalanced: %d ( vs %d )' % (ui.count('('), ui.count(')')))
    if '"use strict"' not in ui:
        problems.append('UI is missing "use strict"')
    notes.append('OK   UI checks (%d KB)' % (len(ui.encode('utf-8')) / 1024))

    # --- action names ---
    if os.path.isdir(ACTIONS):
        known = known_actions()
        used = set(re.findall(r"a:'([A-Za-z_0-9]+)'", ui))
        missing = sorted(u for u in used if u not in known)
        if missing:
            problems.append('actions not found in the game: ' + ', '.join(missing))
        notes.append('OK   %d/%d UI action names exist in BeamNG' % (len(used) - len(missing), len(used)))

    # --- zip ---
    if os.path.isfile(ZIP):
        with zipfile.ZipFile(ZIP) as z:
            names = z.namelist()
            for need in ('scripts/beamconsole/modScript.lua', 'lua/ge/extensions/beamconsole.lua'):
                if need not in names:
                    problems.append('zip is missing ' + need)
            # regression guard: the bare /scripts/modScript.lua path is shared
            # with every other mod in the merged virtual filesystem, and the
            # mods shadow each other - whoever wins, the rest never execute.
            if 'scripts/modScript.lua' in names:
                problems.append('zip must NOT ship scripts/modScript.lua - '
                                'that path collides with other mods and gets shadowed')
            if z.testzip() is not None:
                problems.append('zip is corrupt')
            inner = z.read('lua/ge/extensions/beamconsole.lua').decode('utf-8')
            if '<!DOCTYPE html>' not in inner:
                problems.append('zip does not contain the embedded UI')
        notes.append('OK   zip has %d entries, UI embedded' % len(names))
    else:
        problems.append('zip not built yet: ' + ZIP)

    for n in notes:
        print(n)
    print()
    if problems:
        for p in problems:
            print('PROBLEM: ' + p)
        sys.exit(1)
    print('ALL CHECKS PASSED')


if __name__ == '__main__':
    main()

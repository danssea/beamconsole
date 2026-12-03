#!/usr/bin/env python3
"""
Runs test/test_mod.lua under the lupa Lua runtime.

This is not a syntax check - the real extension file is executed against a fake
luasocket and a fake BeamNG, and the whole request -> action -> state chain is
driven through it. Lua here is 5.5, the game uses LuaJIT (5.1); the extension
avoids anything that differs between them, and this run is what proves it.

Run:  python test/run.py
"""
import io
import os
import sys

from lupa import LuaRuntime

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TEST = os.path.join(ROOT, 'test', 'test_mod.lua')
LUA  = os.path.join(ROOT, 'build', 'beamconsole.lua')

if not os.path.isfile(LUA):
    print('build/beamconsole.lua missing - run build.py first')
    sys.exit(2)

os.chdir(ROOT)

src = io.open(TEST, 'r', encoding='utf-8').read()
src = src.replace("dofile((...) or 'build/beamconsole.lua')", "dofile(%r)" % LUA.replace('\\', '/'))

L = LuaRuntime(unpack_returned_tuples=True)
try:
    L.execute(src)
except Exception as e:
    print('harness crashed:')
    print(e)
    sys.exit(2)

text = L.eval('__RESULT_TEXT')
print(text)

fails = [l for l in text.splitlines() if l.strip().startswith('x ')]
print()
if fails:
    print('%d CHECK(S) FAILED' % len(fails))
    sys.exit(1)
print('ALL LUA TESTS PASSED')

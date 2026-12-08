#!/usr/bin/env python3
"""stg-preflight.py を、subprocess.run が想定外の例外を投げる状況で走らせる（rc=5 のテスト用）。

    run_with_boom.py <stg-preflight.py> <引数…>
"""
import runpy
import subprocess
import sys


def boom(*a, **k):
    raise RuntimeError("boom")


subprocess.run = boom
script = sys.argv[1]
sys.argv = [script] + sys.argv[2:]
runpy.run_path(script, run_name="__main__")

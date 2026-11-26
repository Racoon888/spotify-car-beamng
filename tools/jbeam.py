"""Tolerant reader for BeamNG .jbeam files (JSON with comments, missing and
trailing commas). Returns plain Python objects."""
import json
import re

_TOKEN = re.compile(r'''
    (?P<str>"(?:[^"\\]|\\.)*")            |
    (?P<num>-?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?) |
    (?P<lit>true|false|null)              |
    (?P<punc>[{}\[\]:,])                  |
    (?P<lc>//[^\n]*)                      |
    (?P<bc>/\*.*?\*/)                     |
    (?P<ws>\s+)                           |
    (?P<bad>.)
''', re.S | re.X)


def loads(text):
    out = []
    prev = None  # kind of the previous significant token: 'val', 'open', ':', ','
    for m in _TOKEN.finditer(text):
        k = m.lastgroup
        t = m.group()
        if k in ("ws", "lc", "bc"):
            continue
        if k == "bad":
            continue  # stray characters (BOM etc.)
        if k in ("str", "num", "lit"):
            if prev in ("val", "close"):
                out.append(",")
            out.append(t)
            prev = "val"
        elif t in "{[":
            if prev in ("val", "close"):
                out.append(",")
            out.append(t)
            prev = "open"
        elif t in "}]":
            if out and out[-1] == ",":
                out.pop()  # trailing comma
            out.append(t)
            prev = "close"
        elif t == ":":
            out.append(t)
            prev = ":"
        elif t == ",":
            if prev in ("val", "close"):
                out.append(t)
                prev = ","
    return json.loads("".join(out))

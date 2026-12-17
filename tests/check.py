#!/usr/bin/env python3
"""Uso: check.py ESTADO_JSON 'expresión sobre `state`' — imprime el valor.
Permite aserciones legibles desde run_tests.sh."""
import json
import sys

with open(sys.argv[1]) as fh:
    state = json.load(fh)

def sink_of_input(index):
    inp = next(s for s in state["sink_inputs"] if s["index"] == index)
    return next(d["name"] for d in state["sinks"] if d["index"] == inp["sink"])

def source_of_output(index):
    out = next(s for s in state["source_outputs"] if s["index"] == index)
    return next(d["name"] for d in state["sources"] if d["index"] == out["source"])

def module_ids():
    return sorted(m["index"] for m in state["modules"])

print(eval(sys.argv[2], {"state": state, "sink_of_input": sink_of_input,
                         "source_of_output": source_of_output,
                         "module_ids": module_ids}))

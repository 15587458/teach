#!/usr/bin/env python3
"""Генерує файли VirtualDJ (device + mapper) для AKAI LPD8 у ролі Pioneer RMX-1000.

Запуск:  python3 generate.py            (читає layout.json, пише у ./VirtualDJ)
         python3 generate.py --check    (перевіряє, що згенеровані файли актуальні)

Тільки стандартна бібліотека Python, нічого ставити не треба.
"""
from __future__ import annotations

import argparse
import json
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

HERE = Path(__file__).resolve().parent
AUTHOR = "lpd8-rmx"
VERSION = "800"

# Ефекти, які вимикає кнопка PANIC (FX OFF).
PANIC_TYPES = {"scene", "filter", "hold"}
EQ_VERB = {"low": "eq_low", "mid": "eq_mid", "high": "eq_high"}


class LayoutError(ValueError):
    pass


def _q(name: str) -> str:
    """Назва ефекту в лапках VDJScript."""
    if "'" in name:
        raise LayoutError(f"назва ефекту не може містити апостроф: {name!r}")
    return f"'{name}'"


def fx(target: str, effect: str, rest: str = "") -> str:
    tail = f" {rest}" if rest else ""
    return f"deck {target} effect_active {_q(effect)}{tail}"


def knob_action(knob: dict, isolate_mode: str) -> str | None:
    t = knob.get("type", "none")
    if t == "none":
        return None
    if t == "scene":
        # Як Scene FX на RMX: крутиш з нуля — ефект вмикається, глибина = положення ручки,
        # повернув у нуль — ефект вимкнувся. Працює на мастер-виході.
        e = knob["effect"]
        return (
            f"deck master effect_slider {_q(e)} 1 & "
            f"(param_bigger 2% ? {fx('master', e, 'on')} : {fx('master', e, 'off')})"
        )
    if t == "filter":
        # Біполярний фільтр: ліворуч LPF, праворуч HPF, центр (47..53%) — вимкнено.
        e = knob["effect"]
        return (
            f"deck master effect_slider {_q(e)} 1 & "
            f"(param_bigger 47% ? (param_smaller 53% ? {fx('master', e, 'off')} : {fx('master', e, 'on')})"
            f" : {fx('master', e, 'on')})"
        )
    if t == "isolate":
        if isolate_mode == "off":
            return None
        if isolate_mode != "decks":
            raise LayoutError(f"невідомий режим isolate: {isolate_mode!r} (можна 'decks' або 'off')")
        verb = EQ_VERB.get(knob.get("band", ""))
        if not verb:
            raise LayoutError(f"isolate: band має бути low/mid/high, а не {knob.get('band')!r}")
        return f"(deck all {verb})"
    if t == "param":
        return f"deck master effect_slider {_q(knob['effect'])} {int(knob.get('slider', 1))}"
    raise LayoutError(f"невідомий тип ручки: {t!r}")


def pad_action(pad: dict, panic_effects: list[str]) -> str | None:
    t = pad.get("type", "none")
    if t == "none":
        return None
    if t == "roll":
        # X-PAD Beat Roll: тримаєш — луп-рол на активній деці, відпустив — трек іде далі.
        beats = str(pad["beats"])
        float(beats)  # перевірка, що це число
        return f"deck active loop_roll {beats}"
    if t == "release":
        # Release FX: одне натискання — ефект, що «закінчує» трек на активній деці.
        return fx("active", pad["effect"])
    if t == "hold":
        return fx("master", pad["effect"], "while_pressed")
    if t == "panic":
        if not panic_effects:
            return None
        return " & ".join(fx("master", e, "off") for e in panic_effects)
    raise LayoutError(f"невідомий тип педа: {t!r}")


def control_name(prog: int, kind: str, idx: int) -> str:
    return f"P{prog}_{kind}{idx}"


def validate(layout: dict) -> None:
    ch = layout.get("midi_channel", 1)
    if not (1 <= int(ch) <= 16):
        raise LayoutError("midi_channel має бути від 1 до 16")
    seen_notes: set[int] = set()
    seen_cc: set[int] = set()
    for p in layout["programs"]:
        if len(p["knobs"]) != 8 or len(p["pads"]) != 8:
            raise LayoutError(f"{p['name']}: у LPD8 рівно 8 ручок і 8 педів")
        for k in p["knobs"]:
            cc = int(k["cc"])
            if not 0 <= cc <= 127 or cc in seen_cc:
                raise LayoutError(f"CC {cc} поза діапазоном або повторюється")
            seen_cc.add(cc)
        for pad in p["pads"]:
            n = int(pad["note"])
            if not 0 <= n <= 127 or n in seen_notes:
                raise LayoutError(f"нота {n} поза діапазоном або повторюється")
            seen_notes.add(n)


def panic_list(layout: dict) -> list[str]:
    out: list[str] = []
    for p in layout["programs"]:
        for c in p["knobs"] + p["pads"]:
            if c.get("type") in PANIC_TYPES and c["effect"] not in out:
                out.append(c["effect"])
    return out


def _pretty(root: ET.Element) -> bytes:
    ET.indent(root, space="  ")
    return b'<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(root, encoding="utf-8") + b"\n"


def build(layout: dict) -> dict[str, bytes]:
    """Повертає {відносний шлях: вміст} для всіх файлів VirtualDJ."""
    validate(layout)
    ch = str(int(layout.get("midi_channel", 1)) - 1)  # у VirtualDJ канали з нуля
    iso = layout.get("isolate", "decks")
    panic = panic_list(layout)
    files: dict[str, bytes] = {}

    for variant, driver in layout["driver_names"].items():
        dev_name = f"{layout['device_name']} {variant.upper()}"
        dev = ET.Element("device", {
            "name": dev_name,
            "author": AUTHOR,
            "description": "AKAI LPD8 as Pioneer RMX-1000 style FX unit",
            "type": "MIDI",
            "decks": "1",
            "drivername": driver,
            "version": VERSION,
        })
        mapper = ET.Element("mapper", {"device": dev_name, "author": AUTHOR, "version": VERSION})

        for pi, prog in enumerate(layout["programs"], start=1):
            dev.append(ET.Comment(f" {prog['name']} "))
            mapper.append(ET.Comment(f" {prog['name']} "))
            for ki, k in enumerate(prog["knobs"], start=1):
                name = control_name(pi, "KNOB", ki)
                ET.SubElement(dev, "slider", {"cc": f"0x{int(k['cc']):02X}", "channel": ch, "name": name})
                act = knob_action(k, iso)
                if act:
                    ET.SubElement(mapper, "map", {"value": name, "action": act})
            for ki, pad in enumerate(prog["pads"], start=1):
                name = control_name(pi, "PAD", ki)
                ET.SubElement(dev, "button", {"note": f"0x{int(pad['note']):02X}", "channel": ch, "name": name})
                act = pad_action(pad, panic)
                if act:
                    ET.SubElement(mapper, "map", {"value": name, "action": act})

        slug = f"AKAI_LPD8_RMX_{variant.upper()}"
        files[f"VirtualDJ/Devices/{slug}.xml"] = _pretty(dev)
        files[f"VirtualDJ/Mappers/{slug}.xml"] = _pretty(mapper)

    files["CHEATSHEET.md"] = cheatsheet(layout).encode("utf-8")
    return files


def cheatsheet(layout: dict) -> str:
    lines = [
        "# Шпаргалка: AKAI LPD8 → RMX-1000",
        "",
        "Цей файл згенеровано з `layout.json` (`python3 generate.py`). Не редагуй вручну.",
        "",
        f"MIDI-канал: **{layout.get('midi_channel', 1)}**. Педи в режимі **PAD** (ноти), **Momentary** (не Toggle).",
        "",
    ]
    for prog in layout["programs"]:
        lines += [f"## {prog['name']}", "", "| Ручка | CC | Функція |", "|---|---|---|"]
        for i, k in enumerate(prog["knobs"], start=1):
            label = k["label"]
            if k.get("type") == "isolate" and layout.get("isolate") == "off":
                label += " (вимкнено)"
            lines.append(f"| K{i} | {k['cc']} | {label} |")
        lines += ["", "| Пед | Нота | Функція |", "|---|---|---|"]
        for i, p in enumerate(prog["pads"], start=1):
            lines.append(f"| PAD {i} | {p['note']} | {p['label']} |")
        lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--layout", type=Path, default=HERE / "layout.json")
    ap.add_argument("--out", type=Path, default=HERE)
    ap.add_argument("--check", action="store_true", help="лише перевірити, що файли актуальні")
    args = ap.parse_args(argv)

    try:
        files = build(json.loads(args.layout.read_text(encoding="utf-8")))
    except (LayoutError, KeyError, ValueError) as e:
        print(f"Помилка в {args.layout.name}: {e}", file=sys.stderr)
        return 2

    stale = []
    for rel, data in files.items():
        path = args.out / rel
        if args.check:
            if not path.exists() or path.read_bytes() != data:
                stale.append(rel)
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        print(f"записано {rel}")
    if stale:
        print("Застарілі файли (запусти python3 generate.py):\n  " + "\n  ".join(stale), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

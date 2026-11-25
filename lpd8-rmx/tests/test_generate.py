import json
import sys
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import generate  # noqa: E402


def layout():
    return json.loads((ROOT / "layout.json").read_text(encoding="utf-8"))


class GenerateTests(unittest.TestCase):
    def test_files_up_to_date(self):
        self.assertEqual(generate.main(["--check"]), 0)

    def test_every_mapped_control_exists_in_device(self):
        files = generate.build(layout())
        for variant in ("MK1", "MK2"):
            dev = ET.fromstring(files[f"VirtualDJ/Devices/AKAI_LPD8_RMX_{variant}.xml"])
            mapper = ET.fromstring(files[f"VirtualDJ/Mappers/AKAI_LPD8_RMX_{variant}.xml"])
            self.assertEqual(dev.get("name"), mapper.get("device"))
            names = {c.get("name") for c in dev if isinstance(c.tag, str)}
            self.assertEqual(len(names), 32)
            for m in mapper.iter("map"):
                self.assertIn(m.get("value"), names)
                self.assertEqual(m.get("action").count("("), m.get("action").count(")"))

    def test_channel_is_zero_based(self):
        lay = layout()
        lay["midi_channel"] = 10
        dev = ET.fromstring(generate.build(lay)["VirtualDJ/Devices/AKAI_LPD8_RMX_MK1.xml"])
        self.assertTrue(all(c.get("channel") == "9" for c in dev if isinstance(c.tag, str)))

    def test_isolate_off_removes_eq_maps(self):
        lay = layout()
        lay["isolate"] = "off"
        mapper = generate.build(lay)["VirtualDJ/Mappers/AKAI_LPD8_RMX_MK1.xml"].decode()
        self.assertNotIn("eq_low", mapper)

    def test_duplicate_note_rejected(self):
        lay = layout()
        lay["programs"][1]["pads"][0]["note"] = lay["programs"][0]["pads"][0]["note"]
        with self.assertRaises(generate.LayoutError):
            generate.build(lay)

    def test_scene_knob_turns_effect_off_at_zero(self):
        act = generate.knob_action({"type": "scene", "effect": "Echo"}, "decks")
        self.assertIn("effect_slider 'Echo' 1", act)
        self.assertIn("effect_active 'Echo' off", act)


if __name__ == "__main__":
    unittest.main()

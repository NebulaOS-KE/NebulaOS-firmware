#!/usr/bin/env python3
# Run 20 (2026-10-25): START_PRINT's bed warp soak and the end park.
#
#   - G112: the soak is OFF by default. START_PRINT BED_SOAK=1 soaks,
#     BED_SOAK=0 skips; without BED_SOAK the Mainsail switch
#     [output_pin Bed_Warp_Stabilisation] decides, and it starts at 0.
#   - G111: END_PRINT, CANCEL_PRINT and the end of the cooldown park at
#     X2 Y218 (_CLIENT_VARIABLE park_at_cancel_x/y); the cooldown itself
#     still parks at the bed's middle in front of the fan, PAUSE/M600 keep
#     their own park position.
#
# The macros are rendered with Jinja2 the way Klipper renders gcode_macro
# templates. Usage: python3 tests/print-start-end-macro-tests.py
import configparser
import os
import re
import sys
import unittest

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PRINT_CFG = os.path.join(REPO, "scripts", "build", "overlay", "etc", "nebulaos", "klipper",
                         "print.cfg")


def section(name):
    """The raw lines of [name] in print.cfg (up to the next section)."""
    with open(PRINT_CFG) as f:
        lines = f.read().splitlines()
    start = lines.index("[%s]" % name)
    out = []
    for line in lines[start + 1:]:
        if line.startswith("["):
            break
        out.append(line)
    return out


def variable(macro_name, var):
    for line in section("gcode_macro %s" % macro_name):
        m = re.match(r"variable_%s:\s*(.*)$" % re.escape(var), line)
        if m:
            return m.group(1).strip()
    raise KeyError(var)


def macro(name):
    out, inside = [], False
    for line in section("gcode_macro %s" % name):
        if line.startswith("gcode:"):
            inside = True
            continue
        if inside:
            out.append(line)
    return "\n".join(out)


def render(name, **ctx):
    try:
        import jinja2
    except ImportError:
        raise unittest.SkipTest("jinja2 not installed")
    env = jinja2.Environment("{%", "%}", "{", "}")
    text = env.from_string(macro(name)).render(**ctx)
    return [l.strip() for l in text.splitlines() if l.strip() and not l.strip().startswith("#")]


class Obj(dict):
    __getattr__ = dict.__getitem__


START_END_PARAMS = Obj({
    "start_max_velocity": 400, "start_max_accel": 10000,
    "start_square_corner_velocity": 5.0, "start_preheat_nozzle_temp": 150,
    "start_print_bed_heating_move_bed_distance": 50.0,
    "full_bed_mesh_above_percentage_full": 75.0,
    "bed_warp_wait_multiplier": 8.0, "bed_warp_fraction_wait": 0.75,
    "bed_warp_wait_interval": 15,
})


def start_ctx(switch_value, precise=0):
    return Obj({
        "output_pin Precise_Bed_Mesh": Obj({"value": precise}),
        "gcode_macro END_PRINT": Obj({"started_cooldown": False}),
        "gcode_macro _CLIENT_VARIABLE": Obj({"runout_sensor": ""}),
        "gcode_macro _START_END_PARAMS": START_END_PARAMS,
        "output_pin Bed_Warp_Stabilisation": Obj({"value": switch_value}),
        "heater_bed": Obj({"temperature": 22.0}),
        "toolhead": Obj({"max_velocity": 500.0, "max_accel": 8000.0,
                         "square_corner_velocity": 5.0, "homed_axes": "xyz"}),
        "configfile": Obj({"settings": {}}),
        "gcode_macro _KAMP_Settings": Obj({"purge_clearance": 5.0}),
    })


def warp_line(lines):
    w = [l for l in lines if l.startswith("_WARP_STABILISE")]
    assert len(w) == 1, lines
    return w[0]


class BedSoakTests(unittest.TestCase):
    def test_switch_starts_off(self):
        self.assertIn("value: 0", section("output_pin Bed_Warp_Stabilisation"))

    def test_default_is_no_soak(self):
        lines = render("START_PRINT", params={"BED_TEMP": "85", "EXTRUDER_TEMP": "240"},
                       rawparams="BED_TEMP=85 EXTRUDER_TEMP=240", printer=start_ctx(0))
        self.assertTrue(warp_line(lines).endswith("ENABLE=0"), warp_line(lines))

    def test_bed_soak_1_soaks_even_with_the_switch_off(self):
        lines = render("START_PRINT", params={"BED_TEMP": "85", "BED_SOAK": "1"},
                       rawparams="BED_TEMP=85 BED_SOAK=1", printer=start_ctx(0))
        self.assertTrue(warp_line(lines).endswith("ENABLE=1"), warp_line(lines))

    def test_bed_soak_0_skips_even_with_the_switch_on(self):
        lines = render("START_PRINT", params={"BED_TEMP": "85", "BED_SOAK": "0"},
                       rawparams="BED_TEMP=85 BED_SOAK=0", printer=start_ctx(1))
        self.assertTrue(warp_line(lines).endswith("ENABLE=0"), warp_line(lines))

    def test_no_bed_soak_follows_the_switch(self):
        lines = render("START_PRINT", params={"BED_TEMP": "85"},
                       rawparams="BED_TEMP=85", printer=start_ctx(1))
        self.assertTrue(warp_line(lines).endswith("ENABLE=1"), warp_line(lines))

    def warp(self, enable, switch_value=0, current=22.0):
        params = {"TARGET_TEMP": "85.0", "CURRENT_TEMP": str(current)}
        if enable is not None:
            params["ENABLE"] = str(enable)
        return render("_WARP_STABILISE", params=params, printer=Obj({
            "output_pin Bed_Warp_Stabilisation": Obj({"value": switch_value}),
            "gcode_macro _START_END_PARAMS": START_END_PARAMS}))

    def test_warp_enable_0_skips_with_a_hint(self):
        lines = self.warp(0, switch_value=1)
        self.assertFalse(any(l.startswith("G4") for l in lines), lines)
        self.assertTrue(any("BED_SOAK=1" in l for l in lines), lines)

    def test_warp_enable_1_waits_8_s_per_degree(self):
        lines = self.warp(1)
        self.assertTrue(any("total time of 680 seconds" in l for l in lines), lines)
        waits = sum(int(re.match(r"G4 P(\d+)", l).group(1)) for l in lines if l.startswith("G4"))
        # 45 status lines; the last wait is the 5 s left (SimpleAF rounding)
        self.assertEqual(waits, 44 * 15000 + 5000)

    def test_warp_without_enable_reads_the_switch(self):
        self.assertFalse(any(l.startswith("G4") for l in self.warp(None, switch_value=0)))
        self.assertTrue(any(l.startswith("G4") for l in self.warp(None, switch_value=1)))


def park_ctx(cooldown=False):
    return Obj({
        "toolhead": Obj({"homed_axes": "xyz", "axis_maximum": Obj({"x": 221.0, "y": 223.0, "z": 240.0})}),
        "gcode_macro _CLIENT_VARIABLE": Obj({
            "speed_move": 100.0, "speed_hop": 15.0, "custom_park_dz": 45.0,
            "park_at_cancel_x": float(variable("_CLIENT_VARIABLE", "park_at_cancel_x")),
            "park_at_cancel_y": float(variable("_CLIENT_VARIABLE", "park_at_cancel_y"))}),
        "configfile": Obj({"settings": {"pause_resume": {"recover_velocity": 50.0},
                                        "stepper_y": {"position_max": 223.0}}}),
        "gcode_move": Obj({"homing_origin": Obj({"z": 0.0}),
                           "gcode_position": Obj({"z": 10.0}),
                           "absolute_coordinates": True}),
    })


class EndParkTests(unittest.TestCase):
    def park_move(self, **params):
        lines = render("_TOOLHEAD_PARK_CANCEL_END_PRINT", params=params, printer=park_ctx())
        moves = [l for l in lines if l.startswith("G0 X")]
        self.assertEqual(len(moves), 1, lines)
        return moves[0]

    def test_end_and_cancel_park_at_x2_y218(self):
        self.assertTrue(self.park_move().startswith("G0 X2.0 Y218.0 "), self.park_move())

    def test_end_of_cooldown_parks_at_x2_y218(self):
        self.assertTrue(self.park_move(SKIP_Z_PARK="1").startswith("G0 X2.0 Y218.0 "))

    def test_cooldown_itself_parks_in_front_of_the_fan(self):
        self.assertTrue(self.park_move(COOLDOWN="1").startswith("G0 X2.0 Y111.5 "))

    def test_callers(self):
        self.assertIn("_TOOLHEAD_PARK_CANCEL_END_PRINT", macro("END_PRINT"))
        self.assertIn("_TOOLHEAD_PARK_CANCEL_END_PRINT", macro("CANCEL_PRINT"))
        self.assertIn("_TOOLHEAD_PARK_CANCEL_END_PRINT SKIP_Z_PARK=1", macro("_WAIT_TEMP_COOL_DOWN_END"))

    def test_park_is_inside_the_bed_limits(self):
        cfg = configparser.RawConfigParser(strict=False, inline_comment_prefixes=("#", ";"))
        cfg.read(os.path.join(os.path.dirname(PRINT_CFG), "machine.cfg"))
        x = float(variable("_CLIENT_VARIABLE", "park_at_cancel_x"))
        y = float(variable("_CLIENT_VARIABLE", "park_at_cancel_y"))
        self.assertTrue(cfg.getfloat("stepper_x", "position_min") <= x <= cfg.getfloat("stepper_x", "position_max"))
        self.assertTrue(cfg.getfloat("stepper_y", "position_min") <= y <= cfg.getfloat("stepper_y", "position_max"))

    def test_pause_park_unchanged(self):
        self.assertEqual(variable("_CLIENT_VARIABLE", "custom_park_x"), "0.0")
        self.assertEqual(variable("_CLIENT_VARIABLE", "custom_park_y"), "0.0")



def steps(lines):
    out = []
    for l in lines:
        m = re.match(r"SET_GCODE_VARIABLE MACRO=START_PRINT VARIABLE=step VALUE='\"(.*)\"'$", l)
        if m:
            out.append(m.group(1))
    return out


class StartStepTests(unittest.TestCase):
    """G112 (2026-10-31): START_PRINT says which step it is in (screen step list)."""

    def test_steps_in_order_without_soak(self):
        ctx = start_ctx(0)
        ctx["gcode_macro _NEBULAOS_TIMELAPSE"] = Obj({})
        lines = render("START_PRINT", params={"BED_TEMP": "60"}, rawparams="BED_TEMP=60",
                       printer=ctx)
        self.assertEqual(steps(lines), ["preparing", "heating_bed", "mesh", "heating_nozzle",
                                        "purge", ""])
        # each step is set right before the command it names
        self.assertTrue(lines[lines.index("M190 S60.0  # wait for bed temperature before next step") - 1]
                        .endswith("\"heating_bed\"'"))
        self.assertIn("_NEBULAOS_TIMELAPSE ACTION=START", lines)
        self.assertGreater(lines.index("_NEBULAOS_TIMELAPSE ACTION=START"),
                           lines.index("_LINE_PURGE"))

    def test_soak_step_only_when_soaking(self):
        lines = render("START_PRINT", params={"BED_TEMP": "85", "BED_SOAK": "1"},
                       rawparams="BED_TEMP=85 BED_SOAK=1", printer=start_ctx(0))
        self.assertEqual(steps(lines), ["preparing", "heating_bed", "soak", "mesh",
                                        "heating_nozzle", "purge", ""])

    def test_without_camera_cfg_no_watcher_call(self):
        lines = render("START_PRINT", params={"BED_TEMP": "60"}, rawparams="BED_TEMP=60",
                       printer=start_ctx(0))
        self.assertNotIn("_NEBULAOS_TIMELAPSE ACTION=START", lines)

    def test_filament_abort_clears_the_step(self):
        ctx = start_ctx(0)
        ctx["gcode_macro _CLIENT_VARIABLE"] = Obj({"runout_sensor": "filament_switch_sensor s"})
        ctx["filament_switch_sensor s"] = Obj({"filament_detected": False})
        lines = render("START_PRINT", params={"BED_TEMP": "60"}, rawparams="BED_TEMP=60",
                       printer=ctx)
        self.assertEqual(steps(lines), [""])
        self.assertLess(lines.index("SET_GCODE_VARIABLE MACRO=START_PRINT VARIABLE=step VALUE='\"\"'"),
                        lines.index("CANCEL_PRINT"))

    def test_end_and_cancel_stop_the_watcher_and_clear_the_step(self):
        for name in ("END_PRINT", "CANCEL_PRINT"):
            text = macro(name)
            self.assertIn("_NEBULAOS_TIMELAPSE ACTION=STOP", text, name)
            self.assertIn("VARIABLE=step VALUE='\"\"'", text, name)

    def test_soak_publishes_its_length(self):
        self.assertIn("SET_GCODE_VARIABLE MACRO=START_PRINT VARIABLE=soak_seconds VALUE={total_time}",
                      macro("_WARP_STABILISE"))
        self.assertEqual(variable("START_PRINT", "step"), '""')


MACHINE_CFG = os.path.join(os.path.dirname(PRINT_CFG), "machine.cfg")
PRECISE_ARGS = ("SAMPLES=2 SAMPLES_RESULT=average SAMPLES_TOLERANCE=0.050 "
                "SAMPLES_TOLERANCE_RETRIES=2")


class PreciseMeshTests(unittest.TestCase):
    """#37 (2026-12-07): the "Precise bed mesh" printer setting."""

    def precise_var(self, lines):
        v = [l for l in lines if l.startswith("SET_GCODE_VARIABLE MACRO=START_PRINT VARIABLE=precise_mesh")]
        self.assertEqual(len(v), 1, lines)
        return int(v[0].rsplit("=", 1)[1])

    def start(self, switch, extra=None):
        params = {"BED_TEMP": "60"}
        params.update(extra or {})
        raw = " ".join("%s=%s" % kv for kv in params.items())
        return render("START_PRINT", params=params, rawparams=raw,
                      printer=start_ctx(0, precise=switch))

    def test_switch_starts_off_and_is_remembered(self):
        self.assertIn("value: 0", section("output_pin Precise_Bed_Mesh"))
        with open(PRINT_CFG) as f:
            self.assertIn("[nebulaos_precise_mesh]", f.read().splitlines())
        self.assertEqual(variable("START_PRINT", "precise_mesh"), "0")

    def test_switch_decides_without_a_slicer_parameter(self):
        self.assertEqual(self.precise_var(self.start(0)), 0)
        self.assertEqual(self.precise_var(self.start(1)), 1)

    def test_slicer_parameter_wins_for_one_print(self):
        self.assertEqual(self.precise_var(self.start(0, {"PRECISE_MESH": "1"})), 1)
        self.assertEqual(self.precise_var(self.start(1, {"PRECISE_MESH": "0"})), 0)

    def test_decided_before_the_mesh_step(self):
        lines = self.start(1)
        i = [n for n, l in enumerate(lines) if "VARIABLE=precise_mesh" in l][0]
        self.assertLess(i, lines.index("_START_PRINT_BED_MESH BED_TEMP=60"))
        self.assertEqual(steps(lines), ["preparing", "heating_bed", "mesh", "heating_nozzle",
                                        "purge", ""])

    def mesh(self, precise, extension=True, objects=True, first_layer=()):
        printer = Obj({
            "configfile": Obj({"settings": {"bed_mesh": {}}, "config": Obj({
                "stepper_x": Obj({"position_max": "221"}),
                "stepper_y": Obj({"position_max": "223"})})}),
            "gcode_macro START_PRINT": Obj({"precise_mesh": precise,
                                            "first_layer": list(first_layer)}),
            "gcode_macro _START_END_PARAMS": START_END_PARAMS,
            "gcode_macro _KAMP_Settings": Obj({"purge_clearance": 5.0}),
            "exclude_object": Obj({"objects": [Obj({"polygon": [[90, 90], [110, 110]]})]
                                   if objects else []}),
        })
        if extension:
            printer["nebulaos_precise_mesh"] = Obj({"precise_args": PRECISE_ARGS,
                                                    "probe_args": ""})
        lines = render("_START_PRINT_BED_MESH", params={}, printer=printer)
        cal = [l for l in lines if l.startswith("BED_MESH_CALIBRATE")]
        self.assertEqual(len(cal), 1, lines)
        return cal[0]

    def test_precise_mesh_adds_the_double_tap(self):
        self.assertTrue(self.mesh(1).endswith("START_PRINT=1 " + PRECISE_ARGS), self.mesh(1))
        self.assertTrue(self.mesh(1, objects=False).endswith(PRECISE_ARGS))

    def test_normal_mesh_unchanged(self):
        # #47: without PRINT_MIN/PRINT_MAX the mesh reaches purge_clearance past the objects
        self.assertEqual(self.mesh(0), "BED_MESH_CALIBRATE ADAPTIVE=1 ADAPTIVE_MARGIN=5.0 PROFILE=adaptive START_PRINT=1")

    def test_mesh_covers_the_first_layer_from_the_slicer(self):
        # #47: objects 90..110, the slicer's first layer 88..132 (a brim on one side): the
        # mesh reaches as far as the first layer sticks out most, 22 mm
        self.assertIn("ADAPTIVE_MARGIN=22.0 ", self.mesh(0, first_layer=(88, 88, 132, 132)))
        self.assertNotIn("ADAPTIVE_MARGIN", self.mesh(0, objects=False))

    def test_without_the_extension_a_normal_mesh(self):
        self.assertNotIn("SAMPLES", self.mesh(1, extension=False))

    def test_mesh_travel_250_for_every_mesh(self):
        cfg = configparser.RawConfigParser(strict=False, inline_comment_prefixes=("#",))
        with open(MACHINE_CFG) as f:
            text = "\n".join(l for l in f.read().splitlines() if not l.startswith("#*#"))
        cfg.read_string(text)
        self.assertEqual(cfg.get("bed_mesh", "speed"), "250")


class RetractionAndFactorTests(unittest.TestCase):
    """1.0.2: START_PRINT resets speed/flow and takes the slicer's firmware
    retraction values."""

    def run_start(self, extra, fr=True):
        ctx = start_ctx(0)
        if fr:
            ctx["firmware_retraction"] = Obj({})
        params = {"BED_TEMP": "60"}
        params.update(extra)
        return render("START_PRINT", params=params,
                      rawparams=" ".join("%s=%s" % kv for kv in params.items()), printer=ctx)

    def set_retraction(self, lines):
        s = [l for l in lines if l.startswith("SET_RETRACTION")]
        self.assertLessEqual(len(s), 1, lines)
        return s[0] if s else None

    def test_speed_and_flow_reset_before_heating(self):
        lines = self.run_start({})
        self.assertIn("M220 S100", lines)
        self.assertIn("M221 S100", lines)
        self.assertLess(lines.index("M221 S100"), lines.index("M140 S60.0  # start heating bed dont wait"))

    def test_no_values_no_set_retraction(self):
        self.assertIsNone(self.set_retraction(self.run_start({})))

    def test_all_values(self):
        line = self.set_retraction(self.run_start({
            "RETRACT_LENGTH": "0.8", "RETRACT_SPEED": "40",
            "UNRETRACT_SPEED": "25", "UNRETRACT_EXTRA_LENGTH": "0.05"}))
        self.assertEqual(line, "SET_RETRACTION RETRACT_LENGTH=0.8 RETRACT_SPEED=40.0 "
                               "UNRETRACT_SPEED=25.0 UNRETRACT_EXTRA_LENGTH=0.05")

    def test_unretract_speed_0_takes_retract_speed(self):
        line = self.set_retraction(self.run_start({
            "RETRACT_LENGTH": "0.8", "RETRACT_SPEED": "30", "UNRETRACT_SPEED": "0"}))
        self.assertEqual(line, "SET_RETRACTION RETRACT_LENGTH=0.8 RETRACT_SPEED=30.0 UNRETRACT_SPEED=30.0")

    def test_speed_below_klipper_minimum_is_not_sent(self):
        line = self.set_retraction(self.run_start({
            "RETRACT_LENGTH": "0", "RETRACT_SPEED": "0", "UNRETRACT_SPEED": "0"}))
        self.assertEqual(line, "SET_RETRACTION RETRACT_LENGTH=0.0")

    def test_negative_length_clamped(self):
        line = self.set_retraction(self.run_start({"RETRACT_LENGTH": "-1"}))
        self.assertEqual(line, "SET_RETRACTION RETRACT_LENGTH=0.0")

    def test_without_firmware_retraction_section_nothing_sent(self):
        self.assertIsNone(self.set_retraction(self.run_start({"RETRACT_LENGTH": "0.8"}, fr=False)))

    def test_logged_for_support(self):
        lines = self.run_start({"RETRACT_LENGTH": "0.8"})
        self.assertIn('RESPOND MSG="Firmware retraction from the slicer: RETRACT_LENGTH=0.8"', lines)

class PurgePlacementTests(unittest.TestCase):
    """#45 (1.0.6): the purge line goes in a free strip beside the print, never into it."""

    KEYS = ("purge_height", "tip_distance", "purge_margin", "purge_amount", "flow_rate",
            "smart_park_height", "line_purge_z_hop", "line_purge_retract",
            "line_purge_retract_speed", "purge_min_gap", "purge_edge", "bed_x_max", "bed_y_max",
            "purge_clearance")

    def ctx(self, boxes, fl="outline"):
        # fl: the slicer's PRINT_MIN/PRINT_MAX box; "outline" = exactly the objects'
        # box (no brim/skirt), None = not sent (START_PRINT stores [])
        if fl == "outline":
            fl = (min(b[0] for b in boxes), min(b[1] for b in boxes),
                  max(b[2] for b in boxes), max(b[3] for b in boxes)) if boxes else None
        kamp = Obj({k: float(variable("_KAMP_Settings", k)) for k in self.KEYS})
        objs = [{"polygon": [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]} for x0, y0, x1, y1 in boxes]
        self.info = []
        return dict(printer=Obj({
            "gcode_macro _KAMP_Settings": kamp,
            "toolhead": Obj({"max_velocity": 500.0}),
            "exclude_object": Obj({"objects": objs}),
            "gcode_macro START_PRINT": Obj({"first_layer": list(fl) if fl else []}),
        }), action_respond_info=lambda msg: self.info.append(msg) or "")

    def r(self, name, boxes, fl="outline"):
        # Klipper's config reader drops inline "# ..." comments; so do we here
        return [l.split("#")[0].strip() for l in render(name, **self.ctx(boxes, fl))]

    def purge(self, boxes, fl="outline"):
        lines = self.r("_LINE_PURGE", boxes, fl)
        return lines, self.info

    @staticmethod
    def coord(lines, prefix, axis):
        line = [l for l in lines if l.startswith(prefix) and (" %s" % axis) in l][0]
        return float(re.search(r"%s(-?[0-9.]+)" % axis, line).group(1))

    def test_small_print_purges_in_front_as_before(self):
        lines, info = self.purge([(80, 80, 140, 140)])
        # 15 mm in front of the print, centred on it along X
        self.assertIn("G0 X86.0 Y65.0", lines)
        self.assertIn("G1 X134.0 E48.0 F144.0", lines)
        self.assertIn("front", info[0])

    def test_reporter_print_45_goes_in_the_middle_of_the_front_strip(self):
        # ukiduki1's plate: objects X 6.05..213.95, Y 14.50..205.50; the old macro
        # clamped the line to X=0, 6 mm from the print, into its outline.
        lines, info = self.purge([(6.04716, 14.502, 213.953, 205.498)])
        y = self.coord(lines, "G0 X", "Y")
        self.assertAlmostEqual(y, 7.251, places=2)
        self.assertGreaterEqual(y - 2.5, 0)          # the ~5 mm line stays on the plate
        self.assertLessEqual(y + 2.5, 14.502)         # and off the print
        xs = [self.coord(lines, p, "X") for p in ("G0 X", "G1 X", "G0 X")]
        self.assertTrue(all(5 <= x <= 215 for x in xs), xs)

    def test_no_room_anywhere_only_primes(self):
        lines, info = self.purge([(4, 6, 216, 214)], fl=None)
        self.assertIn("No room for a purge line", info[0])
        self.assertFalse([l for l in lines if l.startswith("G1 X") or l.startswith("G1 Y")])
        self.assertIn("G1 E7.0 F144.0", lines)
        self.assertFalse([l for l in lines if l.startswith("G0 Z0.5")])  # never down to the bed

    def test_narrow_front_uses_widest_other_side(self):
        # 5 mm in front, 60 mm behind: the line goes behind the print
        lines, info = self.purge([(20, 5, 200, 160)])
        self.assertIn("back", info[0])
        y = self.coord(lines, "G0 X", "Y")
        self.assertAlmostEqual(y, 175.0)
        self.assertIn("G1 X134.0 E48.0 F144.0", lines)

    def test_left_side_runs_along_y_inside_the_bed(self):
        lines, info = self.purge([(40, 2, 215, 218)])
        self.assertIn("left", info[0])
        self.assertIn("G0 X25.0 Y86.0", lines)
        self.assertIn("G1 Y134.0 E48.0 F144.0", lines)

    def test_line_end_and_string_break_stay_on_the_bed(self):
        lines, info = self.purge([(190, 100, 214, 140)])   # print near the right edge
        end = self.coord([l for l in lines if l.startswith("G0 X") and "Y" not in l], "G0 X", "X")
        self.assertLessEqual(end, 215.0)

    def test_without_objects_left_edge_as_before(self):
        lines, info = self.purge([], fl=None)
        self.assertIn("left", info[0])
        self.assertIn("unknown", info[0])
        self.assertIn("G0 X5.0 Y86.0", lines)

    # --- #47 (1.0.7): the first layer is larger than the object outlines ---
    # OrcaSlicer 2.5.3, measured on sliced test prints: a 10 mm brim reaches 9.7 mm past
    # the outline, a skirt 3.7 mm, a raft 3.3 mm, supports up to 2 mm; first_layer_print_min/
    # max (PRINT_MIN/PRINT_MAX) contained all of it.

    def test_brim_from_the_slicer_keeps_the_line_off_it(self):
        # outline 20 mm from the front edge, 10 mm brim (to y=8): the 1.0.6 macro drew the
        # line in the middle of the 20 mm strip, y=10 - on the brim
        lines, info = self.purge([(100, 20, 120, 40)], fl=(88, 8, 132, 52))
        self.assertIn("back", info[0])
        self.assertIn("first layer from the slicer", info[0])
        y = self.coord(lines, "G0 X", "Y")
        self.assertGreaterEqual(y - 2.5, 52)

    def test_wide_first_layer_strip_still_in_front(self):
        # 30 mm free in front of the brim: the line stays in front, 15 mm off the brim
        lines, info = self.purge([(100, 40, 120, 60)], fl=(88, 30, 132, 72))
        self.assertIn("front", info[0])
        self.assertAlmostEqual(self.coord(lines, "G0 X", "Y"), 15.0)

    def test_old_start_gcode_adds_the_clearance(self):
        # no PRINT_MIN/PRINT_MAX: the outline grows by purge_clearance (5 mm)
        lines, info = self.purge([(100, 20, 120, 40)], fl=None)
        self.assertIn("front", info[0])
        self.assertIn("object outlines + 5.0 mm", info[0])
        self.assertAlmostEqual(self.coord(lines, "G0 X", "Y"), 7.5)   # middle of 0..15

    def test_reporter_print_45_with_its_brim_only_primes(self):
        # the #45 plate had a 10 mm brim reaching y=4.5 and nearly both side edges
        lines, info = self.purge([(6.04716, 14.502, 213.953, 205.498)],
                                 fl=(-0.03, 4.51, 220.03, 215.49))
        self.assertIn("No room for a purge line", info[0])
        lines, info = self.purge([(6.04716, 14.502, 213.953, 205.498)], fl=None)
        self.assertIn("No room for a purge line", info[0])

    def test_first_layer_box_without_object_labels(self):
        lines, info = self.purge([], fl=(60, 60, 160, 160))
        self.assertIn("front", info[0])
        self.assertIn("no object labels", info[0])
        self.assertAlmostEqual(self.coord(lines, "G0 X", "Y"), 45.0)

    def test_smart_park_follows_the_first_layer_too(self):
        boxes, fl = [(100, 20, 120, 40)], (88, 8, 132, 52)
        start = [l for l in self.r("_LINE_PURGE", boxes, fl) if l.startswith("G0 X")][0]
        self.assertIn(start, self.r("_SMART_PARK", boxes, fl))

    def test_smart_park_parks_over_the_purge_start(self):
        boxes = [(6.04716, 14.502, 213.953, 205.498)]
        purge = self.r("_LINE_PURGE", boxes)
        park = self.r("_SMART_PARK", boxes)
        start = [l for l in purge if l.startswith("G0 X")][0]
        self.assertIn(start, park)
        self.assertIn("G0 Z10.0", park)

    def test_purge_plan_is_the_same_in_both_macros(self):
        def plan(name):
            text = macro(name)
            return text[text.index("# --- purge plan"):text.index("# --- end of purge plan")].split("\n", 1)[1]
        self.assertEqual(plan("_LINE_PURGE"), plan("_SMART_PARK"))


class FirstLayerParameterTests(unittest.TestCase):
    """#47: START_PRINT PRINT_MIN=x,y PRINT_MAX=x,y (the slicer's first-layer box)."""

    def start(self, extra):
        params = {"BED_TEMP": "60"}
        params.update(extra)
        return render("START_PRINT", params=params,
                      rawparams=" ".join("%s=%s" % kv for kv in params.items()),
                      printer=start_ctx(0))

    @staticmethod
    def stored(lines):
        v = [l for l in lines if l.startswith("SET_GCODE_VARIABLE MACRO=START_PRINT VARIABLE=first_layer")]
        assert len(v) == 1, lines
        return v[0].split("VALUE=", 1)[1]

    def test_slicer_box_is_stored_before_mesh_park_and_purge(self):
        lines = self.start({"PRINT_MIN": "93.415,93.415", "PRINT_MAX": "126.585,126.585"})
        self.assertEqual(self.stored(lines), "[93.415,93.415,126.585,126.585]")
        i = [n for n, l in enumerate(lines) if "VARIABLE=first_layer" in l][0]
        self.assertLess(i, [n for n, l in enumerate(lines) if l.startswith("_START_PRINT_BED_MESH")][0])
        self.assertLess(i, lines.index("_SMART_PARK  # park the printhead near the print area"))

    def test_negative_values_from_a_prime_tower_at_the_edge(self):
        lines = self.start({"PRINT_MIN": "-1.00219,87", "PRINT_MAX": "122,207.42"})
        self.assertEqual(self.stored(lines), "[-1.00219,87.0,122.0,207.42]")

    def test_not_sent_clears_the_last_print(self):
        self.assertEqual(self.stored(self.start({})), "[]")

    def test_unfilled_placeholders_are_ignored_and_reported(self):
        lines = self.start({"PRINT_MIN": "{first_layer_print_min[0]},{first_layer_print_min[1]}",
                            "PRINT_MAX": "126,126"})
        self.assertEqual(self.stored(lines), "[]")
        self.assertTrue([l for l in lines if "PRINT_MIN/PRINT_MAX not understood" in l], lines)
        lines = self.start({"PRINT_MIN": "130,130", "PRINT_MAX": "126,126"})   # min > max
        self.assertEqual(self.stored(lines), "[]")


if __name__ == "__main__":
    unittest.main(verbosity=1)

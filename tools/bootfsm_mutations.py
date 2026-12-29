#!/usr/bin/env python3
"""The boot-fsm mutation matrix: docs/boot-fsm-design.md's list, run one
mutation at a time against simisp. Each mutation must turn at least one
check red; the script restores the file after each run. Usage:
python3 tools/bootfsm_mutations.py  (from the repo root; needs git-clean
rtl/boot/bootfsm.v and sim/flash/spiflash_rw.v to start)."""
import subprocess, sys, pathlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
FSM = ROOT / "rtl/boot/bootfsm.v"
MODEL = ROOT / "sim/flash/spiflash_rw.v"

def run_sim():
    r = subprocess.run(["make", "simisp"], cwd=ROOT,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if r.returncode != 0:
        return None
    r = subprocess.run(["./build/sim/tb_isp_vl/tb_isp"], cwd=ROOT,
                       capture_output=True, text=True, timeout=600)
    out = r.stdout
    result = "PASS" if "RESULT: PASS" in out else "FAIL"
    fails = [l.strip() for l in out.splitlines() if "FAIL:" in l]
    return result, fails

def restore(paths):
    subprocess.run(["git", "checkout", "--"] + [str(p) for p in paths], cwd=ROOT, check=True)

def patch(path, old, new, count=1):
    s = path.read_text()
    if count == 1:
        assert old in s, f"anchor missing in {path}: {old[:60]!r}"
        path.write_text(s.replace(old, new, 1))
    else:
        assert s.count(old) == count, f"expected {count} of anchor in {path}"
        path.write_text(s.replace(old, new))

MUTATIONS = [
    ("M1 NAK-drain removed",
     [(FSM, """                S_NAK_DRAIN: begin
                    if (rx_stb) begin
                        drain_cnt <= 32'd0;
                    end else if (drain_cnt == FRAME_IDLE_CYCLES) begin
                        state <= S_DISPATCH;
                    end else begin
                        drain_cnt <= drain_cnt + 32'd1;
                    end
                end""",
           """                S_NAK_DRAIN: begin
                    state <= S_DISPATCH;   /* MUTATION M1: no drain */
                end""")],
     "a command sent inside the NAK drain was swallowed"),

    ("M2 WIP deadline removed + stuck-WIP part",
     [(FSM, """                            if (wip_budget >= WIP_BUDGET_CYCLES) begin""",
           """                            if (1'b0) begin""", 3),
      (MODEL, """						if (busy_countdown == 0)
							WIP = 0;
						else
							busy_countdown = busy_countdown - 1;""",
       """						busy_countdown = 1; /* MUTATION M2: WIP never clears */""")],
     None),

    ("M3 CRC comparator stuck-OK",
     [(FSM, "(crc ^ 32'hFFFFFFFF) != crc_rx",
           "1'b0")],
     "bad-CRC 'W' NAK'd"),

    ("M4 W range check off",
     [(FSM, """                    if (len_reg == 32'd0 || len_reg > 32'd256 ||
                        off_reg > APP_SIZE || len_reg > APP_SIZE - off_reg) begin""",
           """                    if (1'b0) begin /* MUTATION M4 */""")],
     "out-of-range 'W'"),

    ("M5 in-loop sync matcher disabled",
     [(FSM, """                S_DISPATCH: begin
                    if (sync_hit) begin""",
           """                S_DISPATCH: begin
                    if (1'b0) begin /* MUTATION M5 */""")],
     "in-loop sync burst got ACK"),

    ("M6 canary check bypassed",
     [(FSM, "if (canary_shift == 32'hFFFFFFFF) begin",
           "if (1'b0) begin /* MUTATION M6 */")],
     "still a programmer"),

    # The design page's original M7 ("flag before entry") is not a hazard in
    # this architecture: cpu_release rises only after both registers hold
    # their final values, so the trampoline can never observe the
    # intermediate order. The mutation that has teeth is the entry never
    # being latched at all: the trampoline then jumps to 0 and check 11's
    # first-fetch observation goes red.
    ("M7 BOOTENTRY never published (stays 0)",
     [(FSM, """                    f_cmd_op   <= FOP_RELEASE;
                    f_start_r  <= 1'b1;
                    boot_entry <= APP_ENTRY;      /* entry first... */
                    state      <= S_RELEASE2;""",
           """                    f_cmd_op   <= FOP_RELEASE;
                    f_start_r  <= 1'b1;
                    /* MUTATION M7: entry never published -> stays 0 */
                    state      <= S_RELEASE2;""")],
     "first flash-window fetch"),
]

def main():
    dirty = subprocess.run(["git", "status", "--porcelain", "rtl/boot/bootfsm.v", "sim/flash/spiflash_rw.v"],
                            cwd=ROOT, capture_output=True, text=True).stdout.strip()
    if dirty:
        print("refusing: rtl/boot/bootfsm.v / sim/flash/spiflash_rw.v not clean -- commit or stash first")
        sys.exit(1)
    all_ok = True
    for name, patches, expect in MUTATIONS:
        touched = [p for p, _, _, *_ in [(x[0], x[1], x[2], x[3] if len(x) > 3 else 1) for x in patches]]
        for entry in patches:
            path, old, new = entry[0], entry[1], entry[2]
            cnt = entry[3] if len(entry) > 3 else 1
            patch(path, old, new, cnt)
        res = run_sim()
        restore(sorted(set(touched)))
        if res is None:
            print(f"{name}: BUILD/RUN ERROR -- treated as caught? no; investigate")
            all_ok = False
            continue
        result, fails = res
        caught = result == "FAIL"
        expected_hit = (expect is None) or any(expect in f for f in fails)
        status = "CAUGHT" if caught else "!! NOT CAUGHT !!"
        print(f"{name}: {status} ({len(fails)} failing check(s))")
        for f in fails[:3]:
            print(f"    {f}")
        if not expected_hit:
            print(f"    (note: expected catcher {expect!r} not among them)")
            all_ok = False
        if not caught:
            all_ok = False
    print("MATRIX:", "ALL CAUGHT" if all_ok else "GAPS PRESENT")
    sys.exit(0 if all_ok else 2)

main()

import argparse
import hashlib
import pathlib
import statistics
import subprocess
import sys


def count_renderer(root):
    lines = (root / "lib/subscription.sh").read_text().splitlines()

    def section(start, stop):
        return lines[lines.index(start + "() {"):lines.index(stop + "() {")]

    renderer = section("xray_agent_subscription_select_users", "xray_agent_subscription_base64")
    if "xray_agent_yaml_quote() {" in lines:
        renderer += section("xray_agent_yaml_quote", "xray_agent_subscription_prepare_state")
    end = lines.index("xray_agent_subscription_print_supported_protocols() {")
    start = lines.index("xray_agent_subscription_select_rule_lines() {")
    start = lines.index("}", start) + 1
    renderer += lines[start:end]
    template = root / "lib/clash.jq"
    if template.exists():
        renderer += template.read_text().splitlines()
    renderer += [line for line in (root / "install.sh").read_text().splitlines() if "/lib/clash.jq" in line]
    code = [line for line in renderer if line.strip() and not line.lstrip().startswith("#")]
    return len(code), len(renderer)


def benchmark(root, target, cpu):
    script = pathlib.Path(__file__).with_name("clash_benchmark.sh")
    subprocess.run(["taskset", "-c", cpu, "bash", script, root, target, "256", "3"], check=True)
    times = [int(value) for value in (target / "times.ns").read_text().splitlines()]
    if len(times) != 3:
        sys.exit("Incomplete measurements")
    return statistics.median(times)


def compare(root, output):
    before, after = output / "before", output / "after"
    old = benchmark(root, before, args.cpu)
    new = benchmark(pathlib.Path(__file__).resolve().parents[1], after, args.cpu)
    for stream in ("out", "err"):
        reference = (before / f"1.{stream}").read_bytes()
        for directory in (before, after):
            for run in range(1, 4):
                path = directory / f"{run}.{stream}"
                if path.read_bytes() != reference:
                    sys.exit(f"Output mismatch: {path}")
        print(stream, len(reference), "bytes", hashlib.sha256(reference).hexdigest())
    print(f"Median: {old / 1e9:.6f}s -> {new / 1e9:.6f}s, {old / new:.2f}x")
    return old >= 100 * new


parser = argparse.ArgumentParser(description="Compare the menu 13 Mihomo export against a local source snapshot")
parser.add_argument("baseline", type=pathlib.Path)
parser.add_argument("output", type=pathlib.Path)
parser.add_argument("--cpu", default="2")
args = parser.parse_args()
args.output.mkdir(parents=True)
baseline = args.baseline.resolve()
old_lines = count_renderer(baseline)
new_lines = count_renderer(pathlib.Path(__file__).resolve().parents[1])
for label, old, new in zip(("Production", "Physical"), old_lines, new_lines):
    print(f"{label} lines: {old} -> {new}, removed {100 * (old-new) / old:.2f}%", flush=True)
speed_pass = compare(baseline, args.output)
if not speed_pass or 2 * new_lines[0] > old_lines[0]:
    sys.exit("Check thresholds above")

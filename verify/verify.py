#!/usr/bin/env python3
"""Calculates a work unit that Folding@mobile has finished again, all of it and with the same Folding@home core, on a
Windows PC, and compares the results. verify.bat starts it.

  python verify.py [--device PLATFORM:DEVICE] [--list] [--threads N]

The folder "unit" next to this file holds the unit, its results from the iPhone or iPad, and about.json, which names the
core. If it is stopped, the calculation goes on from its last checkpoint the next time. Nothing is sent to Folding@home.

Two correct calculations of a unit are never equal to the last digit: processors round differently, and molecular dynamics
makes any difference grow until the atoms are elsewhere. What has to agree are the forces and energies of one and the same
state, and over the whole run the averages, within the statistical error. So this checks:

- The result files: as many steps, frames and records, up to the same time.
- CPU cores (GROMACS): every energy term of the first step, which both calculate from the same coordinates and add up in
  the same way, and the averages and fluctuations of every term, the temperature and the pressure over all steps.
- GPU cores (OpenMM): the last state's constraints, temperatures, energy and forces, the latter against double precision,
  and the volume and the energies of the solute's bonds, angles and torsions over the whole run."""
import argparse, ctypes, glob, hashlib, io, json, math, os, re, shutil, struct, subprocess, sys, tarfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
WINE = [] if os.name == "nt" else ["wine"]   # to test this script elsewhere
K = 0.00831446261815324          # kJ/mol/K
SIGMAS = 5                       # a check fails beyond this many standard errors, and what the text next to it says

# The cores for processors that calculate with 4 numbers at a time, as the iPhone and the iPad do; AVX2 has 8. By core and
# version, with the SHA-256 of the package.
NARROW = {"a8": "sse2", "a9": "sse4_1"}
NARROW_SHA256 = {"a8 0.0.12": "45e2e1e50c3c51259e30673fce3fb6de5a4774692d65ae187bb60af844491218",
                 "a9 0.0.12": "ebfd291f76be1419f1c114a288230485b06953ec8314975cc135950cb0a4965e"}

report = []
failed = []


def say(text=""):
    print(text, flush=True)
    report.append(text)


def check(ok, name, text):
    say(f"  {'ok    ' if ok else 'FAILED'} {name}: {text}")
    if not ok:
        failed.append(name)


def stop(text):
    raise SystemExit("\n" + text)


# ---- Getting what it takes

def get_packages(gpu):
    """numpy, and OpenMM for GPU units, into the folder of the Python that verify.bat has got"""
    global np, mm
    try:
        import numpy as np
        if gpu:
            import openmm as mm
    except ImportError as e:
        if "FOLDING_CHECK_PACKAGES" in os.environ:
            stop(f"Python's packages don't work on this PC: {e}")
        print("Getting " + ("OpenMM and numpy" if gpu else "numpy") + " from pypi.org...", flush=True)
        if subprocess.run([sys.executable, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--only-binary=:all:", "numpy==2.0.2"]
                          + (["openmm==8.3.1", "msvc-runtime==14.51.36231"] if gpu else [])).returncode:
            stop("They couldn't be downloaded. Is this PC online?")
        sys.exit(75)   # verify.bat starts this again
    if gpu:
        mm.Platform.loadPluginsFromDirectory(mm.Platform.getDefaultPluginsDirectory())


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def get_core(core, kind=""):
    """The core for Windows, from Folding@home's servers. Without its libraries for CUDA and HIP it uses OpenCL, as on the
    iPhone and the iPad."""
    folder = os.path.join(HERE, f"core-{core['name']}-{core['version']}{kind and '-' + kind}")
    exe = os.path.join(folder, f"FahCore_{core['name']}.exe")
    if os.path.isfile(exe):
        return exe
    package = os.path.join(HERE, core["url"].rsplit("/", 1)[1])
    print(f"Getting core {core['name']} {core['version']}{kind and ' (' + kind + ')'} from Folding@home...")
    # Folding@home has the same files on both servers.
    for url in (core["url"], re.sub(r"//cores2?\.", lambda m: "//cores." if "2" in m[0] else "//cores2.", core["url"])):
        if subprocess.run(["curl", "--fail", "--location", "--progress-bar", "--retry", "3", "--output", package, url]).returncode == 0:
            break
    else:
        stop("The core couldn't be downloaded. Is this PC online?")
    if core["sha256"] and sha256(package) != core["sha256"].lower():
        os.remove(package)
        stop("What was downloaded is not the core that this unit needs (its SHA-256 is wrong).")
    print("Unpacking it...")
    shutil.rmtree(folder + ".new", ignore_errors=True)
    os.makedirs(folder + ".new")
    skip = re.compile(r"cuda|hip|cufft|nvrtc|amd_comgr", re.I)
    with tarfile.open(package, "r:bz2") as t:
        for m in t:
            name = os.path.basename(m.name)
            if name == f"FahCore_{core['name']}":   # a8
                name += ".exe"
            if m.isfile() and not skip.search(name):
                with t.extractfile(m) as src, open(os.path.join(folder + ".new", name), "wb") as f:
                    shutil.copyfileobj(src, f)
    os.replace(folder + ".new", folder)
    os.remove(package)
    return exe


# ---- Calculating the unit

def tail(path, size=65536):
    try:
        with open(path, "rb") as f:
            f.seek(max(0, os.path.getsize(path) - size))
            return f.read().decode(errors="replace")
    except OSError:
        return ""


def long(seconds):
    return f"{seconds / 3600:.0f} h {seconds % 3600 / 60:.0f} min" if seconds >= 3600 else f"{seconds / 60:.0f} min"


def progress(log):
    """The step that the core has reached, and how many there are"""
    found = re.findall(r"Completed (\d+) out of (\d+) steps", tail(log))
    return tuple(map(int, found[-1])) if found else None


def watch(core, log):
    """Shows how far the core is, until it ends. Returns the last step."""
    first = last = None
    while core.poll() is None:
        time.sleep(2)
        now = progress(log)
        if not now:
            continue
        step, steps = now
        if first is None:
            first = last = (step, time.time())
        elif step > last[0]:
            last = (step, time.time())
        left = ""
        if last[0] > first[0]:
            pace = (last[0] - first[0]) / (last[1] - first[1])
            left = f", about {long(max(0, (steps - last[0]) / pace - (time.time() - last[1])))} left"
        print(f"  {step / steps * 100:5.1f}%  step {step:,} of {steps:,}{left}        ", end="\r", flush=True)
    return last[0] if last else 0


def command(exe, options):
    line = WINE + [exe, "-dir", "unit", "-suffix", "01", "-version", "8.5.6"] + options
    return line if WINE else line + ["-lifeline", str(os.getpid())]   # it stops if this script is gone


def first_step(exe, threads):
    """The energies of the unit's first step, calculated by this core with this many threads"""
    folder = os.path.join(HERE, "pc", "first")
    shutil.rmtree(folder, ignore_errors=True)
    os.makedirs(os.path.join(folder, "unit"))
    shutil.copyfile(os.path.join(HERE, "unit", "wudata_01.dat"), os.path.join(folder, "unit", "wudata_01.dat"))
    print(f"  Calculating the first step with {threads} threads...", end="\r", flush=True)
    core = subprocess.Popen(command(exe, ["-np", str(threads)]), cwd=folder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        before = None
        for _ in range(600):
            time.sleep(1)
            try:
                with open(os.path.join(folder, "unit", "01", "md.log"), "rb") as f:
                    found = {n: x[0] for n, x in energies(f.read())[2].items()}
            except (OSError, ValueError, TypeError):   # the core hasn't got there yet
                found = None
            if found and found == before:   # complete
                return found
            before = found
            if core.poll() is not None:
                break
        stop("The core for the first step failed on this PC, so there is nothing to compare. This says nothing about the results.")
    finally:
        core.kill()
        core.wait()
        time.sleep(1)   # until Windows lets go of its files
        shutil.rmtree(folder, ignore_errors=True)
        print(" " * 78, end="\r")


def calculate(exe, options):
    """Runs the core until the unit is complete. Returns the folder with its results."""
    work = os.path.join(HERE, "pc", "unit")
    complete = os.path.join(HERE, "pc", "complete")
    if os.path.isfile(complete):
        print("This PC has already calculated the unit.")
        return work
    os.makedirs(work, exist_ok=True)
    if not os.path.isfile(os.path.join(work, "wudata_01.dat")):
        shutil.copyfile(os.path.join(HERE, "unit", "wudata_01.dat"), os.path.join(work, "wudata_01.dat"))
    log = os.path.join(work, "logfile_01.txt")
    print("\nCalculating the whole unit. This takes hours. To stop, press Ctrl+C; to go on later, start verify.bat again.")
    tries, furthest = 0, 0
    while True:
        for name in ("wudata_01.lock", "wuresults_01.dat"):   # left if the last run was cut off
            if os.path.exists(os.path.join(work, name)):
                os.remove(os.path.join(work, name))
        if os.path.exists(log):
            os.replace(log, log[:-4] + time.strftime("-%Y%m%d-%H%M%S.txt"))
        with open(os.path.join(HERE, "pc", "core.log"), "ab") as out:
            core = subprocess.Popen(command(exe, options), cwd=os.path.join(HERE, "pc"), stdout=out, stderr=out,
                                    creationflags=0x4000 if os.name == "nt" else 0)   # below normal priority
            try:
                step = watch(core, log)
            except KeyboardInterrupt:   # the core gets it too
                print("\nStopping. The core writes a checkpoint...")
                try:
                    core.wait(60)
                except subprocess.TimeoutExpired:
                    core.kill()
                stop("Stopped. To go on, start verify.bat again.")
        print(" " * 78, end="\r")
        if core.returncode == 100 and os.path.isfile(os.path.join(work, "wuresults_01.dat")):
            open(complete, "w").close()
            return work
        # It may be a passing problem. So go on from the checkpoint, unless that gets no further.
        tries = 0 if step > furthest else tries + 1
        furthest = max(furthest, step)
        if tries == 3:
            print(tail(log, 1500))
            stop(f"The core failed on this PC (code {core.returncode}), so there is nothing to compare. This says nothing about the\n"
                 f"iPhone's results. The core's log is {log}")
        print(f"  The core stopped (code {core.returncode}). Starting it again from its last checkpoint.")


# ---- Reading results

def unpack(path):
    """The files in wudata_01.dat or wuresults_01.dat: a header of 512 bytes and a tar archive"""
    with open(path, "rb") as f:
        raw = f.read()
    with tarfile.open(fileobj=io.BytesIO(raw[512:])) as t:
        # A core for Windows calls its log ..\logfile_01.txt, one for macOS ../logfile_01.txt or logfile_01.txt.
        return {re.split(r"[\\/]", m.name)[-1]: t.extractfile(m).read() for m in t if m.isfile()}


def xtc_frames(data):
    """Of a trajectory in GROMACS' xtc format: the number of atoms, the step, the time and the box's volume of each frame"""
    frames, at = [], 0
    while at < len(data):
        magic, atoms, step, t = struct.unpack_from(">iiif", data, at)
        box = np.array(struct.unpack_from(">9f", data, at + 16)).reshape(3, 3)
        if magic not in (1995, 2023):
            raise ValueError("not an xtc file")
        at += 56
        if atoms <= 9:
            at += 12 * atoms
        else:   # its precision, 6 limits, the size of the small numbers, and the length of what follows
            at += 32
            wide = magic == 2023
            size = struct.unpack_from(">q" if wide else ">i", data, at)[0]
            at += (8 if wide else 4) + (size + 3) // 4 * 4
        frames.append((atoms, step, t, abs(np.linalg.det(box))))
    if at != len(data):
        raise ValueError("cut off")
    return frames


def table(data):
    """The numbers of an xvg file"""
    return np.array([line.split() for line in data.decode().split("\n") if line and line[0] not in "#@"], float)


# ---- Statistics

def spread(x):
    """The standard error of the mean of a series whose values depend on those before, and how many of them count as one"""
    x = np.asarray(x, float)
    n, d = len(x), x - x.mean()
    if n < 4 or not d.any():
        return 0.0, 1.0
    f = np.fft.rfft(d, 2 * n)
    c = np.fft.irfft(f * f.conj())[:n] / np.arange(n, 0, -1)
    c /= c[0]
    g = 1.0
    for t in range(1, n // 2):
        if c[t] <= 0:
            break
        g += 2 * c[t] * (1 - t / n)
    # Slow changes hide from that, but not from the means of a few long pieces.
    pieces = np.array([p.mean() for p in np.array_split(x, 5)]) if n >= 50 else x
    return max(math.sqrt(x.var(ddof=1) * g / n), pieces.std(ddof=1) / math.sqrt(len(pieces))), g


def steady(x):
    """Has a series gone up and down often enough for its mean to tell something? What depends on the shape of a protein, or
    on a state that the unit changes at random, may do that only a few times in a whole unit."""
    x = np.asarray(x, float)
    parts = [p.std() for p in np.array_split(x, 5)]
    return len(x) / spread(x)[1] >= 25 and max(parts) <= 2 * min(parts)


def compare(name, unit, phone, here, slack=0.0, always=False, more=0.0):
    """Are the means of two series the same but for chance, for this share of them, and for this much more?"""
    a, b = np.asarray(phone, float), np.asarray(here, float)
    if not always and a.std() * b.std() and not (steady(a) and steady(b)):
        return say(f"  -      {name}: {DEVICE} {a.mean():.6g}, PC {b.mean():.6g}{unit and " " + unit}; changes too slowly in this unit to be compared")
    d, e = a.mean() - b.mean(), math.hypot(spread(a)[0], spread(b)[0])
    limit = SIGMAS * e + slack * abs(b.mean()) + more
    check(abs(d) <= limit, name, f"{DEVICE} {a.mean():.6g}, PC {b.mean():.6g}{unit and " " + unit}; {abs(d):.2g} apart, up to {limit:.2g} can be chance")


def belongs(name, unit, value, here):
    """Could one value be of this series?"""
    b = np.asarray(here, float)
    limit = SIGMAS * (1 + 6 / len(b)) * b.std(ddof=1) * math.sqrt(1 + 1 / len(b))   # more, the fewer there are to know it from
    check(abs(value - b.mean()) <= limit, name, f"{DEVICE} {value:.6g}, PC {b.mean():.6g} {unit} on average; {abs(value - b.mean()):.2g} apart, up to {limit:.2g} can be chance")


# ---- Result files

def once(steps):
    """Which of the frames or records with these steps to keep, and what to say about the others. If a core is cut off, all
    that it wrote after its last checkpoint stays in its files, and it writes that again when it goes on. That is so on every
    system: GROMACS doesn't shorten its files when it is built for Folding@home."""
    steps = np.asarray(steps)
    keep = np.append(steps[:-1] < np.minimum.accumulate(steps[::-1])[::-1][1:], True) if len(steps) else np.zeros(0, bool)
    more = len(steps) - keep.sum()
    return keep, f"; {more} more {'is' if more == 1 else 'are'} from before the core was cut off and calculated {'it' if more == 1 else 'them'} again" if more else ""


def check_files(phone, here):
    say("Result files")
    missing = sorted(set(here) - set(phone))
    check(not missing, "files", f"{len(phone)}, with all that this PC's results have" if not missing else "without " + ", ".join(missing))
    for name in sorted(set(phone) & set(here)):
        if name.endswith(".xtc"):
            a, b = xtc_frames(phone[name]), xtc_frames(here[name])
            (keep, more), (mine, _) = (once([f[1] for f in x]) for x in (a, b))
            a, b = ([f[:3] for f, k in zip(x, y) if k] for x, y in ((a, keep), (b, mine)))
            same = a == b
            check(same, name, f"{len(a)} frames of {a[0][0] if a else 0} atoms, this PC has {len(b)}; {'the same' if same else 'other'} steps and times{more}")
        elif name.endswith(".xvg"):
            a, b = table(phone[name]), table(here[name])
            (keep, more), (mine, _) = once(a[:, 0]), once(b[:, 0])
            a, b = a[keep], b[mine]
            same = a.shape == b.shape and (a[:, 0] == b[:, 0]).all()
            check(same and np.isfinite(a).all(), name, f"{len(a)} records of {a.shape[1]} numbers, this PC has {len(b)}; {'the same' if same else 'other'} times{more}")
        elif name.endswith(".gro"):
            a, b = (d.decode().split("\n") for d in (phone[name], here[name]))
            check(len(a) == len(b) and [l[:20] for l in a[1:-2]] == [l[:20] for l in b[1:-2]], name, f"{int(a[1])} atoms, this PC has {int(b[1])}; the same names")
    ends = [re.findall(rb"Completed (\d+) out of +(\d+) steps", f["logfile_01.txt"])[-1:] for f in (phone, here)]
    check(ends[0] == ends[1] and ends[0] and ends[0][0][0] == ends[0][0][1], "steps", f"{int(ends[0][0][0]) if ends[0] else 0:,}, this PC {int(ends[1][0][0]) if ends[1] else 0:,}")


# ---- CPU cores

# The terms to which every atom contributes. The others are those of the solute alone.
WHOLE = ("LJ (SR)", "Coulomb (SR)", "Coul. recip.", "Potential", "Kinetic En.", "Total Energy", "Temperature", "Pressure (bar)",
         "Volume", "Density", "Box-X", "Box-Y", "Box-Z", "pV", "Enthalpy")


def energies(log):
    """From GROMACS' md.log: the steps at which it has printed the energies, their times in ps, and a series for each term"""
    lines = log.decode(errors="replace").split("\n")
    rows, step, i = {}, None, 0
    while i < len(lines):
        if lines[i].split() == ["Step", "Time"]:
            step, now = lines[i + 1].split()
            step = int(step)
        elif "A V E R A G E S" in lines[i]:
            step = None
        elif lines[i].strip() == "Energies (kJ/mol)" and step is not None:
            row = {}
            while i + 2 < len(lines) and lines[i + 1].strip():
                names, values = lines[i + 1], lines[i + 2]
                row.update(zip([names[k:k + 15].strip() for k in range(0, len(names), 15)], map(float, values.split())))
                i += 2
            rows[step] = row | {"Time": float(now)}
        i += 1
    every = int(re.search(rb"nstlog += (\d+)", log)[1])
    first = min(rows)
    steps = [s for s in sorted(rows) if (s - first) % every == 0]   # not those at which it was stopped
    series = {n: np.array([rows[s][n] for s in steps]) for n in rows[first]}
    return np.array(steps), series.pop("Time"), series


def check_cpu(phone, here, core):
    if not all("md.log" in f for f in (phone, here)):
        stop("These results have no md.log to compare. Please check another unit of this core.")
    (steps, time_, a), (steps_here, _, b) = energies(phone["md.log"]), energies(here["md.log"])
    check(np.array_equal(steps, steps_here) and all(np.isfinite(x).all() for x in a.values()), "md.log",
          f"energies at {len(steps)} steps from {steps[0]} to {steps[-1]}, this PC at {len(steps_here)}")
    names = [n for n in b if n in a and (a[n].any() or b[n].any())]
    # In an expanded ensemble the unit turns the solute's interactions on and off at random, and slowly.
    expanded = re.search(rb"free-energy += expanded", here["md.log"])
    if len(names) < len(b) - 6 or len(steps) < 20:
        stop("These results have too few energies to compare. Please check another unit of this core.")

    # GROMACS adds up the energies in single precision. For large ones the rounding then depends on how many numbers the
    # processor adds at a time, and on how many threads share the work: the Coulomb energy of one and the same state can
    # differ by more than 0.1%. The forces, and so the atoms' motion, don't depend on these sums. So for the first step this PC adds
    # up as the iPhone has done, which leaves differences of 0.001%.
    threads = [int(n) for n in re.findall(rb"Using (\d+) OpenMP thread", phone["md.log"])]   # each time that the core started
    narrow = dict(core, url=core["url"].replace("avx2_256", NARROW[core["name"]]), sha256=NARROW_SHA256.get(f"{core['name']} {core['version']}"))
    exe = get_core(narrow, NARROW[core["name"]])
    first = {n: first_step(exe, n) for n in dict.fromkeys(threads)}

    say(f"\nThe first step, which both calculate from the same coordinates and with {threads[0]} threads (kJ/mol)")
    for n in names:
        if n in ("Constr. rmsd", "Pressure (bar)"):   # only rounding, and the small difference of large numbers
            continue
        x, y = a[n][0], first[threads[0]][n]
        check(abs(x - y) <= 5e-5 * abs(y) + 0.01, n, f"{DEVICE} {x:.6g}, PC {y:.6g}")
    def rounding(n):
        """How far the sums of the two whole calculations can be apart for that reason alone"""
        return max(abs(f[n] - b[n][0]) for f in first.values())

    say("\nThe averages over all steps (kJ/mol, K, bar)")
    for n in names:
        if n == "Constr. rmsd":
            check(a[n].mean() <= 2 * b[n].mean() + 1e-7, n, f"{DEVICE} {a[n].mean():.1e}, PC {b[n].mean():.1e}")
        elif n in WHOLE:
            compare(n, "", a[n], b[n], 1e-4, more=0 if n == "Pressure (bar)" else rounding(n))
        elif not n.startswith("Conserved") and not expanded:
            compare(n, "", a[n], b[n], 0.03)
    atoms = re.search(rb"There are: (\d+) Atoms", phone["md.log"])
    for n in names:
        if n.startswith("Conserved") and atoms:   # The pair lists differ with the processor, and the drift with them.
            x, y = (abs(np.polyfit(time_, s[n], 1)[0]) / int(atoms[1]) for s in (a, b))
            check(x <= max(0.005, 3 * y), "Drift of the conserved energy", f"{DEVICE} {x:.1e}, PC {y:.1e} kJ/mol/ps per atom, GROMACS allows for 5e-3")

    say("\nTheir fluctuations (standard deviations)")
    for n in names:
        (_, g), (_, h) = spread(a[n]), spread(b[n])
        if n not in WHOLE or max(g, h) > 3 or not steady(a[n]) or not steady(b[n]):
            continue
        x, y = a[n].std(), b[n].std()
        limit = SIGMAS * math.sqrt((g + h) / (2 * len(steps))) + 0.02
        check(abs(x / y - 1) <= limit, n, f"{DEVICE} {x:.4g}, PC {y:.4g}; {abs(x / y - 1) * 100:.1f}% apart, up to {limit * 100:.1f}% can be chance")


# ---- GPU cores

class State:
    def __init__(self, xml):
        self.state = s = mm.XmlSerializer.deserialize(xml.decode())
        def get(what):
            try:
                return what(asNumpy=True)._value.astype(float)
            except mm.OpenMMException:   # not in there
                return None
        self.x, self.v, self.f = get(s.getPositions), get(s.getVelocities), get(s.getForces)
        self.potential, self.kinetic = s.getPotentialEnergy()._value, s.getKineticEnergy()._value
        self.box = s.getPeriodicBoxVectors(asNumpy=True)._value.diagonal().copy()
        self.steps, self.time = s.getStepCount(), s.getTime()._value


class Model:
    """What the checks need to know of the simulated system"""
    def __init__(self, system):
        self.system = system
        n = system.getNumParticles()
        self.mass = np.array([system.getParticleMass(i)._value for i in range(n)])
        c = [system.getConstraintParameters(i) for i in range(system.getNumConstraints())]
        self.pairs, self.lengths = np.array([(i, j) for i, j, _ in c], int).reshape(-1, 2), np.array([d._value for _, _, d in c])
        # A water is three atoms that are only held together by three constraints among them.
        count = np.bincount(self.pairs.ravel(), minlength=n)
        first = np.flatnonzero((self.mass[:-2] > 15) & (self.mass[:-2] < 17) & (self.mass[1:-1] < 2) & (self.mass[2:] < 2)
                               & (count[:-2] == 2) & (count[1:-1] == 2) & (count[2:] == 2))
        self.water = first[:, None] + np.arange(3)
        self.solute = np.setdiff1d(np.arange(n), self.water)
        forces = system.getForces()
        self.freedom = 3 * np.count_nonzero(self.mass) - len(c) - 3 * any(isinstance(f, mm.CMMotionRemover) for f in forces)
        kept = np.zeros(n, bool); kept[self.solute] = True
        index = np.cumsum(kept) - 1
        inside = kept[self.pairs].all(1)
        self.solute_pairs, self.solute_lengths = index[self.pairs[inside]], self.lengths[inside]
        self.terms, self.nonbonded = {}, None
        for force in forces:
            kind, number, get, atoms = {mm.HarmonicBondForce: ("bonds", "getNumBonds", "getBondParameters", 2),
                                        mm.HarmonicAngleForce: ("angles", "getNumAngles", "getAngleParameters", 3),
                                        mm.PeriodicTorsionForce: ("torsions", "getNumTorsions", "getTorsionParameters", 4)}.get(type(force), (None,) * 4)
            if kind:
                p = [getattr(force, get)(i) for i in range(getattr(force, number)())]
                p = [t for t in p if kept[list(t[:atoms])].all()]
                if p:
                    self.terms[kind] = index[np.array([t[:atoms] for t in p])], *np.array([[getattr(v, "_value", v) for v in t[atoms:]] for t in p], float).T
            if isinstance(force, mm.NonbondedForce):
                self.nonbonded = force

    def bonded(self, x):
        """Energies of the solute's bonds, angles and torsions, from its atoms' coordinates"""
        out = {}
        if "bonds" in self.terms:
            a, r0, k = self.terms["bonds"]
            out["bonds"] = (k / 2 * (np.linalg.norm(x[a[:, 0]] - x[a[:, 1]], axis=1) - r0) ** 2).sum()
        if "angles" in self.terms:
            a, t0, k = self.terms["angles"]
            u, w = x[a[:, 0]] - x[a[:, 1]], x[a[:, 2]] - x[a[:, 1]]
            out["angles"] = (k / 2 * (np.arctan2(np.linalg.norm(np.cross(u, w), axis=1), (u * w).sum(1)) - t0) ** 2).sum()
        if "torsions" in self.terms:
            a, n, phase, k = self.terms["torsions"]
            b1, b2, b3 = x[a[:, 1]] - x[a[:, 0]], x[a[:, 2]] - x[a[:, 1]], x[a[:, 3]] - x[a[:, 2]]
            n1, n2 = np.cross(b1, b2), np.cross(b2, b3)
            phi = np.arctan2((np.cross(n1, n2) * b2).sum(1) / np.linalg.norm(b2, axis=1), (n1 * n2).sum(1))
            out["torsions"] = (k * (1 + np.cos(n * phi - phase))).sum()
        return out

    def stretch(self, x):
        """How far the solute's constrained bonds are from their lengths, root mean square, nm"""
        p = self.solute_pairs
        return math.sqrt(((np.linalg.norm(x[p[:, 0]] - x[p[:, 1]], axis=1) - self.solute_lengths) ** 2).mean())

    def temperatures(self, v):
        """Of all, of the waters' motion as a whole, of their rotation, and of the solute (whose constraints take one
        degree of freedom each)"""
        m, w = self.mass, self.water
        out = {"all": (m[:, None] * v ** 2).sum() / self.freedom}
        if len(w):
            mw, vw = m[w][:, :, None], v[w]
            moving = (mw * vw).sum(1) ** 2 / mw.sum(1)
            out["moving water"] = moving.sum() / (3 * len(w))
            out["rotating water"] = ((mw * vw ** 2).sum() - moving.sum()) / (3 * len(w))
        free = 3 * np.count_nonzero(m[self.solute]) - len(self.solute_pairs)
        if free > 0:
            out["solute"] = (m[self.solute, None] * v[self.solute] ** 2).sum() / free
        return {n: t / K for n, t in out.items()}


def neighbours(centers, others, box, cutoff=1.0, bins=200):
    """Histogram of the distances up to the cutoff between two sets of points in a periodic box"""
    cells = np.floor(box / cutoff).astype(int)
    def sort(x):
        cell = np.minimum((x % box / box * cells).astype(int), cells - 1) @ [cells[1] * cells[2], cells[2], 1]
        order = np.argsort(cell, kind="stable")
        return (x % box)[order], np.searchsorted(cell[order], np.arange(cells.prod() + 1))
    (a, ia), (b, ib) = sort(centers), sort(others)
    total = np.zeros(bins)
    steps = np.array(np.meshgrid(*[[-1, 0, 1]] * 3, indexing="ij")).reshape(3, -1).T
    for c in range(cells.prod()):
        at = np.array([c // (cells[1] * cells[2]), c // cells[2] % cells[1], c % cells[2]])
        near = np.unique((at + steps) % cells @ [cells[1] * cells[2], cells[2], 1])
        p, q = a[ia[c]:ia[c + 1]], np.concatenate([b[ib[k]:ib[k + 1]] for k in near])
        d = p[:, None] - q[None]
        d -= np.round(d / box) * box
        total += np.histogram(np.sqrt((d ** 2).sum(2)), bins, (0, cutoff))[0]
    return total


def structure(model, x, box):
    """Distances from the waters' oxygens to other waters' oxygens and hydrogens, per water and density"""
    o, h, n = x[model.water[:, 0]], x[model.water[:, 1:]].reshape(-1, 3), len(model.water)
    return np.concatenate([neighbours(o, o, box)[40:], neighbours(o, h, box)[30:]]) * box.prod() / n ** 2   # without itself and its own


def unlike(one, many):
    """How a structure differs from the average of others, as a multiple of what chance would do (1: only chance)"""
    mean = many.mean(0)
    use = mean > mean.max() * 0.02
    return ((one - mean)[use] ** 2 / mean[use]).mean() / (1 + 1 / len(many))


class Computer:
    """This PC's GPU, with the core's own settings"""
    def __init__(self, device):
        self.platform = mm.Platform.getPlatformByName(PLATFORM)
        self.properties, self.name = {}, PLATFORM
        if PLATFORM != "OpenCL":
            return
        self.properties = {"Precision": "mixed", "DisablePmeStream": "true"}
        if device:
            self.properties["OpenCLPlatformIndex"], self.properties["DeviceIndex"] = device.split(":")
        system = mm.System()
        system.addParticle(1)
        try:
            c = mm.Context(system, mm.VerletIntegrator(0.001), self.platform, self.properties)
        except mm.OpenMMException as e:
            stop(f"This PC has no GPU that the core can use ({e}).\nIt needs one with OpenCL and double precision, such as those from NVIDIA and AMD, and its driver.")
        p = {k: self.platform.getPropertyValue(c, k) for k in ("OpenCLPlatformIndex", "DeviceIndex", "DeviceName", "OpenCLPlatformName")}
        self.properties.update({k: p[k] for k in ("OpenCLPlatformIndex", "DeviceIndex")})
        self.name = f"{p['DeviceName']} ({p['OpenCLPlatformName']})"
        self.arguments = ["-opencl-platform", p["OpenCLPlatformIndex"], "-opencl-device", p["DeviceIndex"], "-gpu", "0"]

    def context(self, system, integrator):
        return mm.Context(system, integrator, self.platform, self.properties)


def list_devices():
    for platform in range(8):
        for device in range(16):
            system = mm.System()
            system.addParticle(1)
            try:
                c = mm.Context(system, mm.VerletIntegrator(0.001), mm.Platform.getPlatformByName("OpenCL"),
                               {"OpenCLPlatformIndex": str(platform), "DeviceIndex": str(device), "Precision": "single"})
            except mm.OpenMMException:
                break
            p = c.getPlatform()
            print(f"{platform}:{device}  {p.getPropertyValue(c, 'DeviceName')} ({p.getPropertyValue(c, 'OpenCLPlatformName')})")


def evaluate(context, state):
    """Forces and potential energy of a state"""
    context.setPeriodicBoxVectors(*state.state.getPeriodicBoxVectors())
    context.setPositions(state.state.getPositions(asNumpy=True))
    known = context.getParameters()
    for name, value in state.state.getParameters().items():
        if name in known:
            context.setParameter(name, value)
    s = context.getState(getForces=True, getEnergy=True)
    return s.getForces(asNumpy=True)._value.astype(float), s.getPotentialEnergy()._value


def simulate(model, computer, integrator, state, seconds, most):
    """Goes on from a state, to see how much its energies, temperatures and the structure of its water go up and down"""
    context = computer.context(model.system, mm.XmlSerializer.clone(integrator))
    context.setState(state.state)
    context.setStepCount(0)
    out = {"potential": [], "kinetic": [], "temperatures": [], "water": []}
    begin, steps = time.time(), 0
    while steps < most and (time.time() - begin < seconds or len(out["water"]) < 5):
        context.getIntegrator().step(2000)
        steps += 2000
        s = context.getState(getEnergy=True, getPositions=True, getVelocities=True)
        out["potential"].append(s.getPotentialEnergy()._value)
        out["kinetic"].append(s.getKineticEnergy()._value)
        out["temperatures"].append(model.temperatures(s.getVelocities(asNumpy=True)._value))
        out["water"].append(structure(model, s.getPositions(asNumpy=True)._value, s.getPeriodicBoxVectors(asNumpy=True)._value.diagonal()) if len(model.water) else 0)
        print(f"  {steps:,} steps", end="\r", flush=True)
    return out


def read_frames(folder):
    """The atoms' coordinates that the core writes every percent, for the app's viewer"""
    frames = {}
    for path in glob.glob(os.path.join(folder, "viewerFrame*.json")):
        with open(path) as f:
            frames[int(re.search(r"(\d+)\.json$", path)[1])] = np.array(json.load(f), float)
    return [frames[k] for k in sorted(frames)]


def check_state(model, computer, start, end, here, science):
    say("\nThe last state")
    check((end.steps, end.time) == (here.steps, here.time), "step and time", f"{end.steps:,} and {end.time:.10g} ps, this PC {here.steps:,} and {here.time:.10g} ps")
    ok = all(x is not None and np.isfinite(x).all() for x in (end.x, end.v))
    check(ok, "coordinates and velocities", "all are numbers" if ok else "some are missing or not numbers")
    if not ok:
        return
    kinetic = (model.mass[:, None] * end.v ** 2).sum() / 2
    check(abs(end.kinetic / kinetic - 1) < 1e-5, "kinetic energy", f"{end.kinetic:.6g} kJ/mol, from its velocities {kinetic:.6g}")
    if len(model.pairs):
        off, mine = (np.abs(np.linalg.norm(s.x[model.pairs[:, 0]] - s.x[model.pairs[:, 1]], axis=1) / model.lengths - 1).max() for s in (end, here))
        check(off <= max(5e-6, 2 * mine), "constraints", f"{off:.1e} off at most, this PC's {mine:.1e}")

    # All use the same grid for the long-range part, or its error would hide theirs.
    grid = re.search(rb"Ewald parameters: alpha \S+ nx (\d+) ny (\d+) nz (\d+)", science)
    f = model.nonbonded
    if f and grid and f.getNonbondedMethod() in (mm.NonbondedForce.PME, mm.NonbondedForce.LJPME):
        f.setPMEParameters(math.sqrt(-math.log(2 * f.getEwaldErrorTolerance())) / f.getCutoffDistance()._value, *map(int, grid.groups()))
    print("  Calculating its forces in double precision. This takes some minutes...", end="\r", flush=True)
    contexts = (mm.Context(model.system, mm.VerletIntegrator(0.001), mm.Platform.getPlatformByName("Reference")),
                computer.context(model.system, mm.VerletIntegrator(0.001)))
    allowed = [0.0, 0.0, 1e-5]
    for name, s in (("start", start), ("end", end)):
        (exact, energy), (mine, energy_mine) = (evaluate(c, s) for c in contexts)
        size = np.linalg.norm(exact, axis=1)
        def off(force, potential):
            d = np.linalg.norm(force - exact, axis=1)
            return math.sqrt((d ** 2).sum() / (size ** 2).sum()), np.median(d[size > 0] / size[size > 0]), abs(potential / energy - 1)
        a, b = off(s.f, s.potential) if s.f is not None else None, off(mine, energy_mine)
        for o in (b, a) if name == "start" else (b,):   # the unit starts from another device's state and forces
            if o:
                allowed = [max(x, y) for x, y in zip(allowed, o)]
    print(" " * 78, end="\r")
    if a:
        check(a[0] <= 2 * allowed[0] and a[1] <= 2 * allowed[1], "forces", f"{a[0]:.1e} off from double precision, median {a[1]:.1e}; other GPUs {allowed[0]:.1e} and {allowed[1]:.1e}, twice that is allowed")
        check(a[2] <= 2 * allowed[2], "potential energy", f"{a[2]:.1e} off from double precision; twice {allowed[2]:.1e} is allowed")


def check_gpu(phone, here, computer, folder):
    if not all(n in f for f in (phone, here) for n in ("checkpointState.xml", "science.log")):
        stop("These results have no last state to compare. Please check another unit of this core.")
    unit = unpack(os.path.join(HERE, "unit", "wudata_01.dat"))
    system, integrator = (mm.XmlSerializer.deserialize(unit[n].decode()) for n in ("system.xml", "integrator.xml"))
    start, end, mine, model = State(unit["state.xml"]), State(phone["checkpointState.xml"]), State(here["checkpointState.xml"]), Model(system)
    say(f"  {len(model.mass)} atoms, {len(model.water)} waters")
    check_state(model, computer, start, end, mine, phone["science.log"])

    say("\nThe whole run")
    volumes = [np.array([f[3] for f in xtc_frames(r.get("positions.xtc", b""))]) for r in (phone, here)]
    if min(map(len, volumes)) > 3 and volumes[1].std() > 1e-4 * volumes[1].mean():
        compare("volume", "nm³", *volumes, 0.0005, True)   # it depends on the solute's shape too, which changes slowly
    frames = [read_frames(d) for d in (os.path.join(HERE, "unit"), folder)]
    check(len(frames[0]) == len(frames[1]) and all(np.isfinite(x).all() for x in frames[0]), "frames", f"{len(frames[0])}, this PC has {len(frames[1])}")
    last = end.x[model.solute]
    if all(len(f) > 20 and f[-1].shape == last.shape for f in frames) and np.abs(frames[0][-1] - last).max() < 0.1:   # the solute's
        a, b = ([model.bonded(x) for x in f[1:]] for f in frames)
        for kind, slack in (("bonds", 0.003), ("angles", 0.003), ("torsions", 0.03)):   # torsions follow the shape
            if kind in a[0]:
                compare(f"energy of the solute's {kind}", "kJ/mol", [x[kind] for x in a], [x[kind] for x in b], slack, True)
        if len(model.solute_pairs):
            a, b = (max(model.stretch(x) for x in f[1:]) for f in frames)
            check(a <= 1.5 * b, "the solute's constrained bonds", f"{a:.1e} nm off in the worst frame, this PC's {b:.1e}")

    say("\nThe last state among those that this PC finds")
    if model.nonbonded:
        model.nonbonded.setPMEParameters(0, 0, 0, 0)
    s = simulate(model, computer, integrator, mine, 300, 200000)
    belongs("potential energy", "kJ/mol", end.potential, s["potential"])
    belongs("kinetic energy", "kJ/mol", end.kinetic, s["kinetic"])
    for n, t in model.temperatures(end.v).items():
        belongs(f"temperature, {n}", "K", t, [x[n] for x in s["temperatures"]])
    if len(model.water) > 100:
        water = np.array(s["water"])
        a, chance = unlike(structure(model, end.x, end.box), water), [unlike(w, np.delete(water, i, 0)) for i, w in enumerate(water)]
        check(a <= 1.5 * max(chance), "structure of the water", f"differs {a / np.mean(chance):.2f} times as much from this PC's {len(chance)} states as they do from each other ({min(chance) / np.mean(chance):.2f} to {max(chance) / np.mean(chance):.2f})")


# ----

def main():
    global DEVICE, PLATFORM
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--device", help="OpenCL platform and device for GPU units, such as 0:0 (default: the fastest)")
    p.add_argument("--list", action="store_true", help="show the OpenCL devices")
    p.add_argument("--threads", type=int, default=max(1, min(64, (os.cpu_count() or 2) - 1)), help="for CPU units (default: one fewer than this PC has)")
    p.add_argument("--platform", default="OpenCL", help=argparse.SUPPRESS)   # to test the comparison without a GPU
    o = p.parse_args()
    PLATFORM = o.platform
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    with open(os.path.join(HERE, "unit", "about.json"), encoding="utf-8") as f:
        about = json.load(f)
    core, DEVICE = about["core"], about["device"]
    gpu = core["name"].startswith("2")
    get_packages(gpu)
    if o.list:
        return list_devices() if gpu else print("This is a CPU unit.")
    if os.name == "nt":
        ctypes.windll.kernel32.SetThreadExecutionState(0x80000001)   # stay awake
        if not gpu and not ctypes.windll.kernel32.IsProcessorFeaturePresent(40):
            stop("This PC's processor is too old: the core needs AVX2.")

    say(f"Folding@mobile: checking {about['unit']}, core {core['name']} {core['version']}")
    if gpu:
        computer = Computer(o.device)
        say(f"  this PC calculates with {computer.name}")
    folder = calculate(get_core(core), computer.arguments if gpu else ["-np", str(o.threads)])

    say(f"\nComparing the results of the {DEVICE} with this PC's, {time.strftime('%Y-%m-%d %H:%M')}\n")
    try:
        phone, here = (unpack(os.path.join(d, "wuresults_01.dat")) for d in (os.path.join(HERE, "unit"), folder))
        check_files(phone, here)
        if gpu:
            check_gpu(phone, here, computer, folder)
        else:
            check_cpu(phone, here, core)
    except Exception as e:   # a file is damaged
        check(False, "the results", f"can't be read ({type(e).__name__}: {e})")

    line = "=" * 78
    say("\n" + line)
    if failed:
        say(f"  NO MATCH: {', '.join(dict.fromkeys(failed))}\n\n  Don't confirm this unit on the {DEVICE}.")
    else:
        say(f"  MATCH: the {DEVICE} has calculated {about['unit']} correctly.\n\n  Confirm that on the {DEVICE}: Work Units > {about['unit']} > The PC says MATCH.")
    say(line)
    with open(os.path.join(HERE, "report.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(report) + "\n")
    print("\nAll of this is also in report.txt.")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())

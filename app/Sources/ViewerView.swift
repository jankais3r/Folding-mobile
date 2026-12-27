import SwiftUI
import SceneKit

/// A molecule snapshot for the 3D viewer: positions in Ångström, element symbols and bonds.
struct Molecule {
    var symbols: [String] = []
    var frames: [[SIMD3<Float>]] = []   // Å, one entry per trajectory frame (oldest first)
    var times: [Float] = []             // ps
    var bonds: [(Int, Int)] = []
    var source = ""
    var guessedElements = false
    var timesInPs = true
    var positions: [SIMD3<Float>] { frames.last ?? [] }
    var bonded: [Int] = []              // the atoms that have bonds, or all if none has
    var legend: [LegendEntry] = []
}

struct LegendEntry: Hashable { let name: String, color: UIColor; var loose = false }

/// The elements that the viewer knows, in the order of its legend
struct Element {
    let symbol: String, number: Int, mass: Int   // the mass without its fraction
    let name: String, ion: String?, color: UIColor

    static let all = [
        Element("C", 6, 12, "Carbon", 0.5, 0.5, 0.5, onWhite: 0.3),
        Element("H", 1, 1, "Hydrogen", 0.92, 0.92, 0.92, onWhite: 0.72),
        Element("N", 7, 14, "Nitrogen", 0.25, 0.4, 1),
        Element("O", 8, 15, "Oxygen", 0.95, 0.15, 0.15),
        Element("S", 16, 32, "Sulfur", 1, 0.85, 0.2),
        Element("P", 15, 30, "Phosphorus", 1, 0.58, 0),
        Element("F", 9, 18, "Fluorine", 0.56, 0.88, 0.31),
        Element("Cl", 17, 35, "Chlorine", ion: "Chloride ion", 0, 1, 0),
        Element("Br", 35, 79, "Bromine", ion: "Bromide ion", 0.6, 0.4, 0.2),
        Element("I", 53, 126, "Iodine", ion: "Iodide ion", 0.58, 0, 0.58),
        Element("Na", 11, 22, "Sodium", ion: "Sodium ion", 0.67, 0.36, 0.95),
        Element("K", 19, 39, "Potassium", ion: "Potassium ion", 0.5, 0, 0.5),
        Element("Mg", 12, 24, "Magnesium", ion: "Magnesium ion", 0.13, 0.55, 0.13),
        Element("Ca", 20, 40, "Calcium", ion: "Calcium ion", 0.25, 0.75, 0.75),
        Element("Mn", 25, 54, "Manganese", ion: "Manganese ion", 0.61, 0.48, 0.78),
        Element("Fe", 26, 55, "Iron", ion: "Iron ion", 0.88, 0.4, 0.2),
        Element("Cu", 29, 63, "Copper", ion: "Copper ion", 0.78, 0.5, 0.2),
        Element("Zn", 30, 65, "Zinc", ion: "Zinc ion", 0.49, 0.5, 0.69),
    ]
    static let unknown = UIColor.systemPink
    static let bySymbol = Dictionary(uniqueKeysWithValues: all.map { ($0.symbol, $0) })
    static let byNumber = Dictionary(uniqueKeysWithValues: all.map { ($0.number, $0) })
    static let byMass = Dictionary(uniqueKeysWithValues: all.map { ($0.mass, $0) })

    init(_ symbol: String, _ number: Int, _ mass: Int, _ name: String, ion: String? = nil, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, onWhite gray: CGFloat? = nil) {
        self.symbol = symbol; self.number = number; self.mass = mass; self.name = name; self.ion = ion
        let c = UIColor(red: r, green: g, blue: b, alpha: 1)
        color = gray.map { .themed(light: UIColor(white: $0, alpha: 1), dark: c) } ?? c
    }
}

enum MoleculeLoader {
    static let maxFloats = 12_000_000   // ~48 MB of coordinates for the timeline

    /// Prefers the core's viewer files (viewerTop.json + viewerFrameN.json, as the desktop
    /// client's 3D view), and falls back to the XTC trajectory in 01/.
    static func load(unitDir dir: URL) -> Molecule? {
        guard var m = loadViewerJSON(dir) ?? loadXTC(dir) else { return nil }
        let b = Set(m.bonds.flatMap { [$0.0, $0.1] })
        m.bonded = b.isEmpty ? Array(m.symbols.indices) : b.sorted()
        m.legend = legend(m)
        align(&m)
        return m
    }

    /// A molecule tumbles in its water. This turns every frame back to how the first one lies, so that going through
    /// them shows how the molecule itself moves.
    static func align(_ m: inout Molecule) {
        guard m.frames.count > 1 else { return }
        let atoms = m.bonded, n = Double(atoms.count)
        func center(_ p: [SIMD3<Float>]) -> SIMD3<Double> { atoms.reduce(SIMD3<Double>.zero) { $0 + SIMD3<Double>(p[$1]) } / n }
        let first = m.frames[0], to = center(first)
        for f in 1..<m.frames.count {
            let from = center(m.frames[f])
            // Horn's method: the best turn is the quaternion that belongs to the largest eigenvalue of this matrix.
            var x = SIMD3<Double>.zero, y = x, z = x
            for i in atoms {
                let a = SIMD3<Double>(m.frames[f][i]) - from, b = SIMD3<Double>(first[i]) - to
                x += a.x * b; y += a.y * b; z += a.z * b
            }
            var q = [[x.x + y.y + z.z, y.z - z.y, z.x - x.z, x.y - y.x],
                     [y.z - z.y, x.x - y.y - z.z, x.y + y.x, z.x + x.z],
                     [z.x - x.z, x.y + y.x, y.y - x.x - z.z, y.z + z.y],
                     [x.y - y.x, z.x + x.z, y.z + z.y, z.z - x.x - y.y]]
            let size = q.joined().map(abs).reduce(0, +)
            guard size > 0 else { continue }
            for i in 0..<4 { q[i][i] += size }   // none is negative now, and the largest one wins as the matrix is squared
            for _ in 0..<30 {
                let largest = q.joined().map(abs).max()!
                let p = q.map { $0.map { $0 / largest } }
                for i in 0..<4 { for j in 0..<4 { q[i][j] = p[i][0] * p[0][j] + p[i][1] * p[1][j] + p[i][2] * p[2][j] + p[i][3] * p[3][j] } }
            }
            let row = q.max { $0.map { $0 * $0 }.reduce(0, +) < $1.map { $0 * $0 }.reduce(0, +) }!
            let length = row.map { $0 * $0 }.reduce(0, +).squareRoot(), w = row[0] / length
            let v = SIMD3(row[1], row[2], row[3]) / length
            func cross(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> { SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) }
            m.frames[f] = m.frames[f].map {
                let p = SIMD3<Double>($0) - from, t = 2 * cross(v, p)
                return SIMD3<Float>(p + w * t + cross(v, t) + to)
            }
        }
    }

    /// What there is in the picture
    static func legend(_ m: Molecule) -> [LegendEntry] {
        let atoms = Set(m.bonded)
        var bonded = Set<String>(), loose = Set<String>()
        for (i, s) in m.symbols.enumerated() { if atoms.contains(i) { bonded.insert(s) } else { loose.insert(s) } }
        var out = Element.all.filter { bonded.contains($0.symbol) }
            .map { LegendEntry(name: m.guessedElements && $0.symbol == "C" ? "Any other element" : $0.name, color: $0.color) }
        out += Element.all.filter { loose.contains($0.symbol) }.map { LegendEntry(name: $0.ion ?? $0.name + " atom", color: $0.color, loose: true) }
        if bonded.union(loose).contains(where: { Element.bySymbol[$0] == nil }) { out.append(LegendEntry(name: "Other", color: Element.unknown)) }
        return out
    }

    static func loadViewerJSON(_ dir: URL) -> Molecule? {
        guard let td = try? Data(contentsOf: dir.appendingPathComponent("viewerTop.json")),
              let top = try? JSONSerialization.jsonObject(with: td) as? [String: Any],
              let atoms = top["atoms"] as? [Any], !atoms.isEmpty else { return nil }
        let fm = FileManager.default
        var frameFiles = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? [])
            .compactMap { f -> (Int, String)? in
                guard f.hasPrefix("viewerFrame"), f.hasSuffix(".json"),
                      let n = Int(f.dropFirst("viewerFrame".count).dropLast(5)) else { return nil }
                return (n, f)
            }.sorted { $0.0 < $1.0 }
        guard !frameFiles.isEmpty else { return nil }
        let maxFrames = max(1, maxFloats / max(1, atoms.count * 3))
        if frameFiles.count > maxFrames {
            let stride = (frameFiles.count + maxFrames - 1) / maxFrames
            let last = frameFiles.last!
            frameFiles = frameFiles.enumerated().filter { $0.offset % stride == 0 }.map { $0.element }
            if frameFiles.last?.0 != last.0 { frameFiles.append(last) }
        }
        var m = Molecule()
        for a in atoms {
            if let d = a as? [String: Any] { m.symbols.append(normalize((d["symbol"] ?? d["type"] ?? d["element"]) as? String ?? "C")); continue }
            let a = a as? [Any] ?? [], name = a.first as? String ?? "C", number = a.count > 4 ? (a[4] as? NSNumber)?.intValue ?? 0 : 0
            // Name, charge, radius, mass and atomic number. The CPU cores give the atom's name in the protein, such as CA
            // for its alpha carbon. Core 28 gives the element, or "?" for one it doesn't know, with the mass for a number.
            let e = name == "?" ? Element.byMass[number] : Element.byNumber[number]
            m.symbols.append(e?.symbol ?? (name == "?" ? name : normalize(element(fromAtomName: name))))
        }
        let count = m.symbols.count
        m.bonds = (top["bonds"] as? [[Any]] ?? []).compactMap { p in
            guard p.count >= 2, let i = (p[0] as? NSNumber)?.intValue, let j = (p[1] as? NSNumber)?.intValue,
                  i >= 0, j >= 0, i < count, j < count else { return nil }
            return (i, j)
        }
        for (n, f) in frameFiles {
            guard let fd = try? Data(contentsOf: dir.appendingPathComponent(f)),
                  let fj = try? JSONSerialization.jsonObject(with: fd) else { continue }
            let coords: [Any] = (fj as? [Any]) ?? ((fj as? [String: Any]).flatMap { d in d.values.first { $0 is [Any] } as? [Any] }) ?? []
            var pos: [SIMD3<Float>] = []
            pos.reserveCapacity(coords.count)
            for c in coords {
                guard let v = c as? [Any], v.count >= 3 else { continue }
                let f = v.prefix(3).map { ($0 as? NSNumber)?.floatValue ?? 0 }
                pos.append(SIMD3(f[0], f[1], f[2]))
            }
            if pos.count == m.symbols.count { m.frames.append(pos); m.times.append(Float(n)) }
        }
        guard let first = m.frames.first else { return nil }
        if let nm = inNanometers(first, m.bonds) ?? (top["units"] as? String).map({ $0.uppercased() == "NANOMETER" }), nm {
            m.frames = m.frames.map { $0.map { $0 * 10 } }
        }
        if m.bonds.isEmpty { m.bonds = guessBonds(m) } else if let box = box(dir) { gather(&m, box) }
        m.timesInPs = false
        m.source = "viewer frames, \(m.symbols.count) atoms"
        return m
    }

    /// The unit that a core names may be wrong: core 28 says "A" and writes nanometers. Bonds are 1 to 2 Å long.
    static func inNanometers(_ p: [SIMD3<Float>], _ bonds: [(Int, Int)]) -> Bool? {
        guard !bonds.isEmpty else { return nil }
        return bonds.map { simd_distance(p[$0.0], p[$0.1]) }.sorted()[bonds.count / 2] < 0.5
    }

    /// The periodic box of a GPU unit, in Å: OpenMM's vectors at the start of the unit's state.xml or system.xml
    static func box(_ dir: URL) -> [SIMD3<Float>]? {
        for f in ["01/state.xml", "01/system.xml"] {
            guard let h = try? FileHandle(forReadingFrom: dir.appendingPathComponent(f)) else { continue }
            defer { try? h.close() }
            guard let d = try? h.read(upToCount: 4096) else { continue }
            let text = String(decoding: d, as: UTF8.self)
            let v = ["A", "B", "C"].compactMap { name -> SIMD3<Float>? in
                guard let r = text.range(of: "<\(name) x=\"[^>]*>", options: .regularExpression) else { return nil }
                let n = text[r].split(separator: "\"").compactMap { Float($0) }
                return n.count == 3 ? SIMD3(n[0], n[1], n[2]) * 10 : nil
            }
            if v.count == 3, v[0].x > 0, v[1].y > 0, v[2].z > 0 { return v }
        }
        return nil
    }

    /// The box repeats in all directions, and a GPU core lets its molecules drift through it for as long as the project
    /// runs, so they end up far apart. This moves each of them to its copy that is nearest to the largest one.
    static func gather(_ m: inout Molecule, _ box: [SIMD3<Float>]) {
        let n = m.symbols.count
        var parent = Array(0..<n)
        func root(_ i: Int) -> Int {
            var i = i
            while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }
            return i
        }
        for (i, j) in m.bonds { parent[root(i)] = root(j) }
        var groups = Array(Dictionary(grouping: 0..<n, by: root).values)
        guard groups.count > 1, let largest = groups.indices.max(by: { groups[$0].count < groups[$1].count }) else { return }
        let main = groups.remove(at: largest)
        func some(_ g: [Int], _ most: Int) -> [Int] { stride(from: 0, to: g.count, by: max(1, g.count / most)).map { g[$0] } }
        let shape = some(main, 200), around = [-1, 0, 1].map { Float($0) }
        for f in m.frames.indices {
            let center = main.reduce(SIMD3<Float>.zero) { $0 + m.frames[f][$1] } / Float(main.count)
            for g in groups {
                let c = g.reduce(SIMD3<Float>.zero) { $0 + m.frames[f][$1] } / Float(g.count)
                var d = c - center
                d -= box[2] * (d.z / box[2].z).rounded()
                d -= box[1] * (d.y / box[1].y).rounded()
                d -= box[0] * (d.x / box[0].x).rounded()
                var shift = center + d - c
                if g.count > 1 {   // of a molecule, the copy that touches the largest one rather than the one with the nearest center
                    let own = some(g, 30).map { m.frames[f][$0] + shift }, others = shape.map { m.frames[f][$0] }
                    var best = Float.greatestFiniteMagnitude, move = SIMD3<Float>.zero
                    for x in around { for y in around { for z in around {
                        let s = box[0] * x + box[1] * y + box[2] * z
                        var near = Float.greatestFiniteMagnitude
                        for a in own { for b in others { near = min(near, simd_distance_squared(a + s, b)) } }
                        if near < best { best = near; move = s }
                    }}}
                    shift += move
                }
                for i in g { m.frames[f][i] += shift }
            }
        }
    }

    static func loadXTC(_ dir: URL) -> Molecule? {
        let fm = FileManager.default
        let sub = dir.appendingPathComponent("01")
        func newest(_ ext: String) -> URL? {
            let files = ((try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == ext }
            return files.max { a, b in
                let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return da < db
            }
        }
        guard let xtcURL = newest("xtc"), let data = try? Data(contentsOf: xtcURL), !data.isEmpty else { return nil }
        let maxAtoms = 1_000_000
        var last = [Float](repeating: 0, count: 3 * 200_000)
        var frame = xtc_frame()
        var nframes: Int32 = 0
        let ok = data.withUnsafeBytes { raw -> Int32 in
            xtc_read_last(raw.bindMemory(to: UInt8.self).baseAddress, data.count, &frame, &last, Int32(min(maxAtoms, 200_000)), &nframes)
        }
        guard ok != 0, frame.natoms > 0, nframes > 0 else {
            logW("viewer", "cannot decode \(xtcURL.lastPathComponent)")
            return nil
        }
        let n = Int(frame.natoms)
        let maxFrames = max(1, maxFloats / (n * 3))
        let stride = (Int(nframes) + maxFrames - 1) / maxFrames
        let cap = (Int(nframes) + stride - 1) / stride
        var xyz = [Float](repeating: 0, count: cap * n * 3)
        var times = [Float](repeating: 0, count: cap)
        var boxes = [Float](repeating: 0, count: cap * 9)
        let got = Int(data.withUnsafeBytes { raw -> Int32 in
            xtc_read_frames(raw.bindMemory(to: UInt8.self).baseAddress, data.count, Int32(n), Int32(stride), Int32(cap), &xyz, &times, &boxes)
        })
        var m = Molecule()
        func unwrap(_ base: Int, _ box: SIMD3<Float>, _ src: UnsafeBufferPointer<Float>) -> [SIMD3<Float>] {
            // Unwrap periodic boundaries so the molecule is not split across the box
            var out: [SIMD3<Float>] = []; out.reserveCapacity(n)
            var sum = SIMD3<Float>(repeating: 0)
            for i in 0..<n {
                var p = SIMD3(src[base + 3 * i], src[base + 3 * i + 1], src[base + 3 * i + 2])
                if i > 0, box.x > 0, box.y > 0, box.z > 0 {
                    let d = p - sum / Float(i)
                    p -= box * (d / box).rounded(.toNearestOrEven)
                }
                sum += p
                out.append(p * 10) // nm -> Å
            }
            return out
        }
        xyz.withUnsafeBufferPointer { b in
            for f in 0..<got {
                m.frames.append(unwrap(f * n * 3, SIMD3(boxes[f * 9], boxes[f * 9 + 4], boxes[f * 9 + 8]), b))
                m.times.append(times[f])
            }
        }
        if m.times.last != frame.time {  // make sure the newest frame is shown even with a stride
            let bx = withUnsafeBytes(of: frame.box) { Array($0.bindMemory(to: Float.self)) }
            last.withUnsafeBufferPointer { m.frames.append(unwrap(0, SIMD3(bx[0], bx[4], bx[8]), $0)) }
            m.times.append(frame.time)
        }
        // Keep consecutive frames continuous: shift each frame's molecule by whole boxes
        // so its centre stays next to the previous frame's centre.
        for f in 1..<max(1, m.frames.count) {
            let bi = min(f, got - 1) * 9
            let box = SIMD3(boxes[max(0, bi)], boxes[max(0, bi) + 4], boxes[max(0, bi) + 8]) * 10
            guard box.x > 0, box.y > 0, box.z > 0 else { continue }
            let c0 = m.frames[f - 1].reduce(SIMD3<Float>(repeating: 0), +) / Float(n)
            let c1 = m.frames[f].reduce(SIMD3<Float>(repeating: 0), +) / Float(n)
            let shift = box * ((c1 - c0) / box).rounded(.toNearestOrEven)
            if shift != SIMD3(repeating: 0) { m.frames[f] = m.frames[f].map { $0 - shift } }
        }
        // Atom names from a .gro of the same system, if the core wrote one
        if let gro = newest("gro"), let names = groNames(gro, count: n) {
            m.symbols = names.map { normalize(element(fromAtomName: $0)) }
        } else {
            m.guessedElements = true
            m.symbols = guessElements(m.positions)
        }
        m.bonds = guessBonds(m)
        m.source = "\(xtcURL.lastPathComponent), \(nframes) frames\(stride > 1 ? " (every \(stride). shown)" : ""), \(n) atoms"
        return m
    }

    static func groNames(_ url: URL, count: Int) -> [String]? {
        guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = s.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > count + 2 else { return nil }
        return lines[2..<(2 + count)].map { l in
            let c = Array(l)
            return c.count >= 15 ? String(c[10..<15]).trimmingCharacters(in: .whitespaces) : "C"
        }
    }

    static func element(fromAtomName n: String) -> String {
        let letters = n.filter { $0.isLetter }
        let two = String(letters.prefix(2)).capitalized
        if ["Cl", "Br", "Na", "Mg", "Zn", "Fe"].contains(two) && letters.uppercased() == letters.uppercased().prefix(2) { return two }
        return String(letters.prefix(1))
    }

    static func normalize(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard let f = t.first else { return "C" }
        return String(f).uppercased() + t.dropFirst().lowercased()
    }

    /// Without names: an atom whose nearest neighbour is closer than 1.12 Å is a hydrogen.
    static func guessElements(_ p: [SIMD3<Float>]) -> [String] {
        guard p.count <= 5000 else { return Array(repeating: "C", count: p.count) }
        return p.indices.map { i in
            var best = Float.greatestFiniteMagnitude
            for j in p.indices where j != i { best = min(best, simd_distance(p[i], p[j])) }
            return best < 1.12 ? "H" : "C"
        }
    }

    static func guessBonds(_ m: Molecule) -> [(Int, Int)] {
        let p = m.positions
        guard p.count <= 20_000 else { return [] }
        // Spatial hash with 2 Å cells
        var grid: [SIMD3<Int32>: [Int]] = [:]
        func cell(_ v: SIMD3<Float>) -> SIMD3<Int32> { SIMD3(Int32((v.x / 2).rounded(.down)), Int32((v.y / 2).rounded(.down)), Int32((v.z / 2).rounded(.down))) }
        for (i, v) in p.enumerated() { grid[cell(v), default: []].append(i) }
        var out: [(Int, Int)] = []
        for (i, v) in p.enumerated() {
            let c = cell(v)
            for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                for j in grid[c &+ SIMD3(Int32(dx), Int32(dy), Int32(dz))] ?? [] where j > i {
                    let h = m.symbols[i] == "H" || m.symbols[j] == "H"
                    if m.symbols[i] == "H" && m.symbols[j] == "H" { continue }
                    let d = simd_distance(v, p[j])
                    if d > 0.4 && d < (h ? 1.25 : 1.9) { out.append((i, j)) }
                }
            }}}
        }
        return out
    }
}

struct ViewerView: View {
    @EnvironmentObject var e: Engine
    @State private var molecule: Molecule?
    @State private var choice = ""
    @State private var message = ""
    @State private var frame: Double = 0
    @State private var playing = false
    @State private var scrubbing = false
    @State private var visible = false   // the tab is on screen (TabView keeps hidden tabs alive)
    @AppStorage("viewerLegend") private var showLegend = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                if let m = molecule {
                    let last = m.frames.count - 1
                    let idx = min(max(0, Int(frame)), last)
                    MoleculeSceneView(molecule: m, frame: idx, active: visible).ignoresSafeArea()
                    controls(m, idx, last)
                } else {
                    ContentUnavailableView("No structure yet", systemImage: "atom",
                                           description: Text(message.isEmpty ? "Start folding and the core writes a trajectory frame every few minutes." : message))
                }
            }
            .overlay(alignment: .topLeading) { if showLegend, let m = molecule { LegendView(entries: m.legend).transition(.opacity) } }
            .navigationTitle("Protein")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { withAnimation { showLegend.toggle() } } label: {
                        Label(showLegend ? "Hide the color legend" : "Show the color legend", systemImage: showLegend ? "circle.hexagongrid.fill" : "circle.hexagongrid")
                    }.disabled(molecule == nil)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Work unit", selection: $choice) {
                            ForEach(e.units) { u in Text(u.title + " · " + u.id.prefix(6)).tag(u.dir.path) }
                        }
                        Button { reload() } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    } label: { Image(systemName: "list.bullet") }
                }
            }
            .onAppear {
                visible = true
                if choice.isEmpty { choice = (e.activeUnit ?? GPUFolding.shared.unit)?.dir.path ?? e.units.first?.dir.path ?? "" }
                reload()
            }
            .onDisappear { visible = false; playing = false }
            .onChange(of: choice) { reload(jumpToEnd: true) }
            // New frames while folding: look every 30 s, only while the viewer is on screen
            .task(id: visible) {
                while visible && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 30_000_000_000)
                    if visible && (e.coreState == .running || GPUFolding.shared.active) && !playing { reload() }
                }
            }
            .task(id: playing) {
                while playing && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard playing, let m = molecule else { break }
                    if Int(frame) >= m.frames.count - 1 { playing = false } else { frame += 1 }
                }
            }
        }
    }

    /// Over the scene, on glass
    private func controls(_ m: Molecule, _ idx: Int, _ last: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if last > 0 {
                HStack(spacing: 14) {
                    Button { togglePlay(last) } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill").font(.title3).contentTransition(.symbolEffect(.replace)).frame(width: 30, height: 30)
                    }
                    .accessibilityLabel(playing ? "Pause" : "Play")
                    // Without `step`: with one, iOS taps at each frame only if there are few of them.
                    Slider(value: Binding { frame } set: { if $0.rounded() != frame { frame = $0.rounded() } }, in: 0...Double(last)) { editing in
                        scrubbing = editing
                        if editing { playing = false }
                    }
                    .sensoryFeedback(.selection, trigger: idx) { _, _ in scrubbing }
                }
                HStack {
                    Text(m.timesInPs ? timeLabel(m.times[idx]) : "Viewer frame \(Int(m.times[idx]))")
                    Spacer()
                    Text("\(idx + 1) of \(last + 1)")
                }.font(.caption.monospacedDigit())
            }
            Text(m.source).font(.caption2).foregroundStyle(.secondary)
            if m.guessedElements {
                Text("This core writes only the ligand coordinates and no atom names, so elements are guessed.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.horizontal, 18).padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .padding(.horizontal, 16).padding(.bottom, 10)
    }

    func togglePlay(_ last: Int) {
        if !playing && Int(frame) >= last { frame = 0 }
        playing.toggle()
    }

    func timeLabel(_ ps: Float) -> String {
        ps >= 1000 ? String(format: "t = %.2f ns", ps / 1000) : String(format: "t = %.0f ps", ps)
    }

    func reload(jumpToEnd: Bool = false) {
        guard !choice.isEmpty else { molecule = nil; return }
        let dir = URL(fileURLWithPath: choice)
        let wasAtEnd = jumpToEnd || molecule == nil || Int(frame) >= (molecule?.frames.count ?? 1) - 1
        let before = molecule.map { "\($0.source)|\($0.frames.count)|\($0.times.last ?? 0)" }
        DispatchQueue.global(qos: .userInitiated).async {
            let m = MoleculeLoader.load(unitDir: dir)
            DispatchQueue.main.async {
                let key = m.map { "\($0.source)|\($0.frames.count)|\($0.times.last ?? 0)" }
                if key != nil && key == before { return }   // nothing new: keep the scene as it is
                molecule = m
                message = m == nil ? "This work unit has no trajectory frame yet." : ""
                if let m {
                    if wasAtEnd { frame = Double(m.frames.count - 1) }
                    else { frame = min(frame, Double(m.frames.count - 1)) }
                    logD("viewer", "showing \(m.source), \(m.frames.count) frame(s), \(m.bonds.count) bonds")
                }
            }
        }
    }
}

/// Which color is which element
private struct LegendView: View {
    let entries: [LegendEntry]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(entries, id: \.self) { l in
                HStack(spacing: 8) {
                    Circle().fill(Color(uiColor: l.color)).frame(width: 12, height: 12)
                    Text(l.name).font(.caption)
                }
            }
            if entries.contains(where: \.loose) {
                Text("Loose balls are ions in the\nwater, which isn't shown.").font(.caption2).foregroundStyle(.secondary).padding(.top, 2)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .padding(.leading, 16).padding(.top, 8)
        .accessibilityElement(children: .combine)
    }
}

/// Stick model: each bond is two half-cylinders in the colours of its atoms, atoms are small
/// joints (unbonded atoms such as ions get a larger ball). Nodes are built once per molecule
/// and only moved when the timeline frame changes.
struct MoleculeSceneView: UIViewRepresentable {
    let molecule: Molecule
    let frame: Int
    let active: Bool   // false while the tab is hidden: the scene (and its spin) is paused
    @Environment(\.colorScheme) private var scheme

    static let stick: CGFloat = 0.15

    func makeCoordinator() -> Coord { Coord() }

    /// The camera's angle is that of the shorter side.
    final class TurningView: SCNView {
        override func layoutSubviews() {
            super.layoutSubviews()
            pointOfView?.camera?.projectionDirection = bounds.width < bounds.height ? .horizontal : .vertical
        }
    }

    final class Coord {
        var key = ""
        var shown = -1
        var holder = SCNNode()
        var atoms: [SCNNode] = []
        var halves: [(SCNNode, SCNNode)] = []
        var materials: [String: SCNMaterial] = [:]   // by element
        var painted: ColorScheme?
    }

    func makeUIView(context: Context) -> SCNView {
        let v = TurningView()
        v.allowsCameraControl = true
        v.autoenablesDefaultLighting = true
        v.antialiasingMode = .multisampling4X
        build(v, context.coordinator)
        v.scene?.isPaused = !active
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        let c = context.coordinator
        if c.key != molecule.source + "|\(molecule.frames.count)|\(molecule.times.last ?? 0)" { build(v, c) }
        else if c.shown != frame { place(c, frame) }
        if c.painted != scheme { paint(v, c) }
        if v.scene?.isPaused != !active { v.scene?.isPaused = !active }
    }

    /// The molecule is on white or on black.
    func paint(_ v: SCNView, _ c: Coord) {
        c.painted = scheme
        let traits = UITraitCollection(userInterfaceStyle: scheme == .light ? .light : .dark)
        v.backgroundColor = scheme == .light ? .white : .black
        for (s, m) in c.materials { m.diffuse.contents = (Element.bySymbol[s]?.color ?? Element.unknown).resolvedColor(with: traits) }
    }

    func build(_ v: SCNView, _ c: Coord) {
        let m = molecule
        c.key = m.source + "|\(m.frames.count)|\(m.times.last ?? 0)"
        let scene = SCNScene()
        c.holder = SCNNode(); c.atoms = []; c.halves = []; c.materials = [:]
        func mat(_ s: String) -> SCNMaterial {
            if let x = c.materials[s] { return x }
            let x = SCNMaterial(); x.lightingModel = .blinn
            c.materials[s] = x; return x
        }
        var bonded = [Bool](repeating: false, count: m.symbols.count)
        for (i, j) in m.bonds { bonded[i] = true; bonded[j] = true }
        var joint: [String: SCNSphere] = [:], ball: [String: SCNSphere] = [:], cyl: [String: SCNCylinder] = [:]
        let seg = m.symbols.count > 3000 ? 6 : 12
        for (i, s) in m.symbols.enumerated() {
            let g: SCNSphere
            if bonded[i] {
                g = joint[s] ?? { let x = SCNSphere(radius: Self.stick); x.segmentCount = seg; x.firstMaterial = mat(s); joint[s] = x; return x }()
            } else {
                g = ball[s] ?? { let x = SCNSphere(radius: 0.35); x.segmentCount = seg * 2; x.firstMaterial = mat(s); ball[s] = x; return x }()
            }
            let n = SCNNode(geometry: g); c.atoms.append(n); c.holder.addChildNode(n)
        }
        func half(_ s: String) -> SCNNode {
            let g = cyl[s] ?? { let x = SCNCylinder(radius: Self.stick, height: 1); x.radialSegmentCount = seg; x.firstMaterial = mat(s); cyl[s] = x; return x }()
            let n = SCNNode(geometry: g); c.holder.addChildNode(n); return n
        }
        for (i, j) in m.bonds { c.halves.append((half(m.symbols[i]), half(m.symbols[j]))) }
        paint(v, c)
        let spin = SCNNode(); spin.addChildNode(c.holder)
        scene.rootNode.addChildNode(spin)
        spin.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 40)))
        place(c, frame)
        // As large as the view allows for what has bonds. Ions may be outside of it.
        let shown = sticks(m.frames.last ?? []), center = centroid(shown)
        let extent = shown.map { simd_length($0 - center) }.max() ?? 10
        let cam = SCNNode(); cam.camera = SCNCamera()
        cam.camera?.fieldOfView = 45
        cam.camera?.projectionDirection = v.bounds.width < v.bounds.height ? .horizontal : .vertical
        cam.camera?.zFar = Double(extent * 10 + 100)
        cam.position = SCNVector3(0, 0, extent * 2.6 + 2)
        scene.rootNode.addChildNode(cam)
        v.scene = scene
        v.pointOfView = cam
    }

    /// Without the ions
    func sticks(_ p: [SIMD3<Float>]) -> [SIMD3<Float>] { p.isEmpty ? [] : molecule.bonded.map { p[$0] } }

    func centroid(_ p: [SIMD3<Float>]) -> SIMD3<Float> {
        p.isEmpty ? .zero : p.reduce(SIMD3<Float>(repeating: 0), +) / Float(p.count)
    }

    func place(_ c: Coord, _ f: Int) {
        let m = molecule
        guard f >= 0, f < m.frames.count else { return }
        c.shown = f
        let raw = m.frames[f]
        let ctr = centroid(sticks(raw))
        let p = raw.map { $0 - ctr }
        for (i, n) in c.atoms.enumerated() where i < p.count { n.simdPosition = p[i] }
        let up = SIMD3<Float>(0, 1, 0)
        for (k, (i, j)) in m.bonds.enumerated() {
            let a = p[i], b = p[j], d = b - a
            let len = simd_length(d)
            let (h1, h2) = c.halves[k]
            guard len > 0.01 else { h1.isHidden = true; h2.isHidden = true; continue }
            let q = simd_quatf(from: up, to: d / len)
            let mid = (a + b) / 2
            for (n, from) in [(h1, a), (h2, b)] {
                n.isHidden = false
                n.simdPosition = (from + mid) / 2
                n.simdOrientation = q
                n.simdScale = SIMD3(1, len / 2, 1)
            }
        }
    }
}

import UIKit
import SwiftUI

/// Which cores have been checked on this device. The first unit that a core completes has to be calculated again on a Windows
/// PC, by the same core and with the same result (verify/). Until the user has confirmed that, the core's results stay here.
enum Verification {
    struct Passed: Codable { let unit: String, date: Date }

    static let key = "verifiedCores"   // of the UserDefaults
    static func all(_ stored: Data? = UserDefaults.standard.data(forKey: key)) -> [String: Passed] { stored.flatMap { try? JSONDecoder().decode([String: Passed].self, from: $0) } ?? [:] }
    /// "28 8.3.1 iPhone18,1": another version is another core, and a backup can come from another device.
    private static func name(_ core: String) -> String { core + " " + Hardware.model }

    static func passed(_ core: String, _ all: [String: Passed] = all()) -> Passed? { all[name(core)] }

    static func confirm(_ u: WorkUnit) {
        var a = all()
        a[name(u.coreName)] = Passed(unit: u.prcg, date: Date())
        UserDefaults.standard.set(try? JSONEncoder().encode(a), forKey: key)
        logI("check", "core \(u.coreName) is confirmed: a PC has calculated \(u.prcg) with the same result")
    }

    /// A ZIP with the unit, its results and what a PC needs to calculate it again. The PC downloads the core itself.
    static func export(_ u: WorkUnit) throws -> URL {
        let type = CoreInfo.normalize(u.coreType ?? "").dropFirst(2), version = CoreInfo.version(ofURL: u.coreURL ?? "")
        // A GPU core is the one for Windows.
        let package = u.slot == .gpu ? CoreInfo.Package(url: u.coreURL ?? "", sha256: u.coreSHA ?? "")
            : CoreInfo.cpu.first { $0.name == type && $0.version == version }?.windows
        guard let package, let scripts = Bundle.main.url(forResource: "verify", withExtension: nil) else {
            throw FahNet.NetError(msg: "This build doesn't know the Windows version of core \(u.coreName).")
        }
        let fm = FileManager.default
        let all = fm.temporaryDirectory.appendingPathComponent("check"), name = "folding-check-\(type)-" + u.prcg.replacingOccurrences(of: " ", with: "-")
        let folder = all.appendingPathComponent(name), unit = folder.appendingPathComponent("unit"), zip = all.appendingPathComponent(name + ".zip")
        try? fm.removeItem(at: all)
        try fm.createDirectory(at: all, withIntermediateDirectories: true)
        try fm.copyItem(at: scripts, to: folder)
        try fm.createDirectory(at: unit, withIntermediateDirectories: true)
        // The frames for the viewer are a GPU unit's only record of what it did in between.
        let frames = u.slot == .gpu ? try fm.contentsOfDirectory(atPath: u.dir.path).filter { $0.hasPrefix("viewerFrame") } : []
        for f in ["wudata_01.dat", "wuresults_01.dat"] + frames {
            try fm.copyItem(at: u.dir.appendingPathComponent(f), to: unit.appendingPathComponent(f))
        }
        let about: [String: Any] = ["unit": u.prcg, "device": UIDevice.current.model,
                                    "core": ["name": String(type), "version": version, "url": package.url, "sha256": package.sha256]]
        try JSONSerialization.data(withJSONObject: about, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]).write(to: unit.appendingPathComponent("about.json"))
        try pack(folder, into: zip)
        try? fm.removeItem(at: folder)
        logI("check", "exported \(u.id) as \(zip.lastPathComponent), \((try? fm.attributesOfItem(atPath: zip.path)[.size] as? Int) ?? 0) bytes")
        return zip
    }

    /// iOS makes a ZIP of a folder that is to be uploaded, and removes it after the block.
    private static func pack(_ folder: URL, into zip: URL) throws {
        var failed: NSError?, copied = Result<Void, Error>.success(())
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &failed) { made in
            copied = Result { try FileManager.default.copyItem(at: made, to: zip) }
        }
        if let failed { throw failed }
        try copied.get()
    }
}

/// On the page of a unit whose results wait for a check
struct VerificationSection: View {
    @EnvironmentObject var e: Engine
    let unit: WorkUnit
    @State private var busy = false
    @State private var problem = ""
    @State private var zip: Export?
    @State private var asks = false
    private struct Export: Identifiable { let id: URL }

    var body: some View {
        Section {
            Button { Task { await export() } } label: {
                HStack {
                    Label("Export ZIP for a Windows PC", systemImage: "square.and.arrow.up")
                    if busy { Spacer(); ProgressView() }
                }
            }.disabled(busy)
            Button { asks = true } label: { Label("The PC says MATCH", systemImage: "checkmark.seal") }
            if !problem.isEmpty { Text(problem).font(.caption).foregroundStyle(.orange) }
        } header: { Text("Check on a PC") } footer: {
            Text("This device hasn't proven yet that core \(unit.coreName) calculates correctly here. So before its results go to Folding@home, a Windows PC calculates this whole unit again with the same core and compares the results. Unpack the ZIP on the PC and follow readme.txt. After a match, the app can submit the results of this core from then on.")
        }
        .sheet(item: $zip) { ShareSheet(file: $0.id) }
        .alert("Did the PC say MATCH?", isPresented: $asks) {
            Button("Yes, it matches") { e.confirm(unit) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only confirm this if verify.bat ended with MATCH for \(unit.prcg). The results of core \(unit.coreName) can be submitted from then on.")
        }
    }

    private func export() async {
        busy = true; problem = ""
        defer { busy = false }
        do { zip = Export(id: try await Task.detached { try Verification.export(unit) }.value) }
        catch { problem = "The export failed: \(error.localizedDescription)"; logE("check", problem) }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let file: URL
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: [file], applicationActivities: nil) }
    func updateUIViewController(_ c: UIActivityViewController, context: Context) {}
}

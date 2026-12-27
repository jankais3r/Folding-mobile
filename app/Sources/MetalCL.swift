import Foundation

/// OpenCL on Metal (gpu/), which the GPU cores compute with
enum MetalCL {
    /// Failed builds and command buffers, and where the GPU's time goes. Windows.run starts a new one.
    static let log = Paths.logs.appendingPathComponent("metalcl.log")
    static let library = Paths.frameworks.appendingPathComponent("libfahdoubles.dylib")

    /// Compares what the GPU makes of doubles, which it has only in software, with the processor's results, to the last bit.
    /// Returns what is wrong, or nil.
    static func checkDoubles(millions: Int32) -> String? {
        typealias Event = @convention(c) (UnsafePointer<CChar>, Int32) -> Void   // as in gpu/doubles.h
        typealias Check = @convention(c) (Int32, Event) -> Int32
        guard let h = dlopen(library.path, RTLD_NOW | RTLD_LOCAL), let f = dlsym(h, "fah_check_doubles") else {
            return "The check of the GPU did not load: \(dlerror().map { String(cString: $0) } ?? "no fah_check_doubles")"
        }
        let event: Event = { text, wrong in if wrong != 0 { logE("gpu", String(cString: text)) } else { logI("gpu", String(cString: text)) } }
        switch unsafeBitCast(f, to: Check.self)(millions, event) {
        case 0: return nil
        case 1: return "This GPU's double precision gave wrong results, so nothing was started. The app's log says which."
        default: return "This GPU's double precision could not be checked, so nothing was started. The app's log says why."
        }
    }
}

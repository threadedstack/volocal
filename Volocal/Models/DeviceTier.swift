import Foundation

/// D01: device capability tier (ported from PocketPal's device-rules classifier: RAM band x SoC class -> tier).
enum DeviceTier: String, Codable, CaseIterable, Comparable, Sendable {
    case low, mid, high, flagship

    private var rank: Int { Self.allCases.firstIndex(of: self)! }
    static func < (a: DeviceTier, b: DeviceTier) -> Bool { a.rank < b.rank }

    /// Largest `minRamGB` (PocketPal's per-model RAM requirement) a catalog entry may declare and still be offered on this tier.
    var maxModelMinRamGB: Double {
        switch self {
        case .low: return 2.0
        case .mid: return 3.0
        case .high: return 4.0
        case .flagship: return 8.0
        }
    }
}

enum SocClass: String, Codable, Sendable { case entry, mid, flagship }

struct DeviceProfile: Equatable, Sendable {
    let identifier: String
    let chip: String
    let socClass: SocClass
    let ramBytes: UInt64
    let ramBand: String
    let tier: DeviceTier

    var json: [String: Any] {
        ["identifier": identifier, "chip": chip, "socClass": socClass.rawValue,
         "ramBytes": ramBytes, "ramBand": ramBand, "deviceTier": tier.rawValue]
    }
}

enum DeviceTierClassifier {
    /// RAM bands (upper bounds inclusive), PocketPal `classifier.ram_bands`.
    static let ramBands: [(id: String, maxBytes: UInt64?)] = [
        ("lt-3", 3_221_225_472), ("3-4", 4_294_967_296), ("4-6", 6_442_450_944),
        ("6-8", 8_589_934_592), ("8-plus", nil),
    ]

    /// PocketPal `classifier.tier_matrix`: (ram band, soc class) -> tier.
    static let matrix: [String: [SocClass: DeviceTier]] = [
        "lt-3": [.entry: .low, .mid: .low, .flagship: .low],
        "3-4": [.entry: .low, .mid: .low, .flagship: .mid],
        "4-6": [.entry: .low, .mid: .mid, .flagship: .high],
        "6-8": [.entry: .mid, .mid: .high, .flagship: .high],
        "8-plus": [.entry: .mid, .mid: .high, .flagship: .flagship],
    ]

    static let chipClass: [String: SocClass] = [
        "A10": .entry, "A11": .entry, "A12": .entry, "A12X": .entry, "A12Z": .entry, "A13": .entry,
        "A14": .mid, "A15": .mid, "A16": .mid, "A17": .mid, "A17 Pro": .flagship, "A18": .mid,
        "A18 Pro": .flagship, "A19": .flagship, "A19 Pro": .flagship,
        "M1": .flagship, "M2": .flagship, "M3": .flagship, "M4": .flagship, "M5": .flagship,
    ]

    /// iPhone machine identifier -> chip (PocketPal `device_id_to_chip`, iPhone rows).
    static let iPhoneChip: [String: String] = {
        var m: [String: String] = [:]
        func add(_ ids: [String], _ chip: String) { for i in ids { m["iPhone\(i)"] = chip } }
        add(["10,1", "10,2", "10,3", "10,4", "10,5", "10,6"], "A11")
        add(["11,2", "11,4", "11,6", "11,8"], "A12")
        add(["12,1", "12,3", "12,5", "12,8"], "A13")
        add(["13,1", "13,2", "13,3", "13,4"], "A14")
        add(["14,2", "14,3", "14,4", "14,5", "14,6", "14,7", "14,8"], "A15")
        add(["15,2", "15,3", "15,4", "15,5"], "A16")
        add(["16,1", "16,2"], "A17 Pro")
        add(["17,1", "17,2"], "A18 Pro")
        add(["17,3", "17,4", "17,5"], "A18")
        add(["18,1", "18,2"], "A19 Pro")
        add(["18,3", "18,4"], "A19")
        return m
    }()

    static func ramBand(_ bytes: UInt64) -> String {
        for b in ramBands { if let max = b.maxBytes { if bytes <= max { return b.id } } else { return b.id } }
        return "8-plus"
    }

    /// Chip + class for a machine id. Unknown ids use PocketPal's family fallback (new iPhones by major number, iPads by RAM).
    static func chipAndClass(identifier: String, ramBytes: UInt64) -> (chip: String, cls: SocClass) {
        if let chip = iPhoneChip[identifier], let cls = chipClass[chip] { return (chip, cls) }
        let isPhone = identifier.hasPrefix("iPhone"), isPad = identifier.hasPrefix("iPad")
        let major = Int(identifier.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })) ?? 0
        if isPhone, major >= 18 { return ("unknown", .flagship) }
        if isPhone, major >= 15 { return ("unknown", .mid) }
        if isPad, major >= 16, ramBytes >= 8_589_934_592 { return ("unknown", .flagship) }
        if isPad { return ("unknown", .mid) }
        return ("unknown", .entry)
    }

    static func classify(identifier: String, ramBytes: UInt64) -> DeviceProfile {
        let (chip, cls) = chipAndClass(identifier: identifier, ramBytes: ramBytes)
        let band = ramBand(ramBytes)
        return DeviceProfile(identifier: identifier, chip: chip, socClass: cls, ramBytes: ramBytes, ramBand: band,
                             tier: matrix[band]?[cls] ?? .low)
    }

    /// Machine identifier: `utsname.machine` on hardware, `SIMULATOR_MODEL_IDENTIFIER` in the Simulator.
    static func machineIdentifier() -> String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty { return sim }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    static func current() -> DeviceProfile {
        classify(identifier: machineIdentifier(), ramBytes: ProcessInfo.processInfo.physicalMemory)
    }
}

import Foundation

/// The Swift runtime's demangler. Returns a string the caller frees, or nil.
@_silgen_name("swift_demangle")
private func swift_demangle(
    _ mangledName: UnsafePointer<CChar>?,
    _ mangledNameLength: Int,
    _ outputBuffer: UnsafeMutablePointer<CChar>?,
    _ outputBufferSize: UnsafeMutablePointer<Int>?,
    _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?

/// Something a Swift file declares or uses, as the compiler names it in a `.swiftdeps` file.
public struct DependencyKey: Hashable, Sendable, CustomStringConvertible {
    public enum Kind: UInt8, Sendable {
        case topLevel = 0
        case nominal = 1
        case potentialMember = 2
        case member = 3
        case dynamicLookup = 4
        case externalDepend = 5
        case sourceFileProvide = 6
    }

    public var kind: UInt8
    /// The mangled name of the type that holds a member, or empty.
    public var context: String
    public var name: String

    public var description: String {
        let kindName: String
        switch Kind(rawValue: kind) {
        case .topLevel: kindName = "top-level"
        case .nominal: kindName = "type"
        case .potentialMember: kindName = "members of"
        case .member: kindName = "member"
        case .dynamicLookup: kindName = "dynamic"
        case .externalDepend: kindName = "module"
        case .sourceFileProvide: kindName = "file"
        case nil: kindName = "kind \(kind)"
        }
        if context.isEmpty { return "\(kindName) \(name)" }
        let type = Self.readableType(context)
        return name.isEmpty ? "\(kindName) \(type)" : "\(kindName) \(type).\(name)"
    }

    /// A mangled type name such as `5MyApp4HomeC` as `MyApp.Home`.
    /// Returns the input when the Swift runtime cannot demangle it.
    static func readableType(_ mangled: String) -> String {
        let symbol = "$s" + mangled + "D"
        guard let demangled = swift_demangle(symbol, symbol.utf8.count, nil, nil, 0) else { return mangled }
        defer { free(demangled) }
        let text = String(cString: demangled)
        return text == symbol ? mangled : text
    }

    /// A 64-bit hash that is the same in every run.
    var stableHash: UInt64 {
        var hash: UInt64 = 1469598103934665603
        func mix(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        mix(kind)
        for byte in context.utf8 { mix(byte) }
        mix(0)
        for byte in name.utf8 { mix(byte) }
        return hash
    }
}

/// What one source file gives to the rest of its module and what it takes from it.
///
/// The compiler writes this next to each object file (`Foo.swiftdeps`). zapr reads it to decide
/// which other files a change reaches, the same way the Swift driver does for an incremental
/// build: a change inside a function body reaches no other file, while a changed declaration
/// reaches the files that use it.
public struct FileDependencies: Sendable {
    public struct Provided: Sendable {
        public var key: DependencyKey
        /// A hash of the declaration, when the compiler gives one. Types have one that covers
        /// their members. Other declarations are covered by the file's interface hash.
        public var fingerprint: String?
    }

    /// A hash of everything in the file that is outside function bodies and type bodies.
    public var interfaceHash: String?
    public var provides: [UInt64: Provided] = [:]
    /// Hashes of the keys the file uses, sorted.
    public var depends: [UInt64] = []

    public init() {}

    public init(contentsOf path: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
        try self.init(data: data)
    }

    public init(data: Data) throws {
        guard data.count >= 8, data.prefix(4).elementsEqual("DEPS".utf8) else {
            throw ZaprError("not a .swiftdeps file")
        }
        var identifiers: [String] = [""]
        var dependsSet = Set<UInt64>()
        var current: (key: DependencyKey, provides: Bool)?
        var currentFingerprint: String?
        var provided: [UInt64: Provided] = [:]
        var interface: String?

        func finishNode() {
            guard let node = current else { return }
            let hash = node.key.stableHash
            if node.key.kind == DependencyKey.Kind.sourceFileProvide.rawValue {
                if interface == nil { interface = currentFingerprint }
            } else if node.provides {
                // A declaration has two nodes, for its interface and its implementation. Keep
                // one entry, with the fingerprint if either node has it.
                if let existing = provided[hash], existing.fingerprint != nil { return }
                provided[hash] = Provided(key: node.key, fingerprint: currentFingerprint)
            } else {
                dependsSet.insert(hash)
            }
        }

        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var stream = Bitstream(bytes: buffer.bindMemory(to: UInt8.self), offset: 4)
            try stream.readBlocks { record in
                switch record.code {
                case 2: // A node: kind, aspect, context, name, provides.
                    guard record.operands.count >= 5 else { return }
                    finishNode()
                    let context = Int(record.operands[2]), name = Int(record.operands[3])
                    guard context < identifiers.count, name < identifiers.count else {
                        current = nil
                        return
                    }
                    current = (
                        DependencyKey(kind: UInt8(truncatingIfNeeded: record.operands[0]), context: identifiers[context], name: identifiers[name]),
                        record.operands[4] != 0
                    )
                    currentFingerprint = nil
                case 3: // The fingerprint of the node before it.
                    currentFingerprint = record.blob.map { String(decoding: $0, as: UTF8.self) }
                case 5: // An identifier. Identifier 0 is the empty string.
                    identifiers.append(record.blob.map { String(decoding: $0, as: UTF8.self) } ?? "")
                default:
                    break
                }
            }
        }
        finishNode()
        self.interfaceHash = interface
        self.provides = provided
        self.depends = dependsSet.sorted()
    }

    /// The keys that differ between `old` and `new`: the declarations whose users must be compiled
    /// again. Empty when only function bodies changed.
    public static func changedKeys(old: FileDependencies, new: FileDependencies) -> [UInt64: DependencyKey] {
        var changed: [UInt64: DependencyKey] = [:]
        let interfaceChanged = old.interfaceHash != new.interfaceHash
        for (hash, entry) in new.provides {
            guard let before = old.provides[hash] else {
                changed[hash] = entry.key
                continue
            }
            if before.fingerprint != entry.fingerprint {
                changed[hash] = entry.key
            } else if entry.fingerprint == nil, interfaceChanged {
                // No hash of its own: the file's interface hash is all that is known about it.
                changed[hash] = entry.key
            }
        }
        for (hash, entry) in old.provides where new.provides[hash] == nil {
            changed[hash] = entry.key
        }
        return changed
    }

    /// Whether the file uses one of `keys`.
    public func uses(anyOf keys: [UInt64: DependencyKey]) -> DependencyKey? {
        if keys.count < 16 {
            for (hash, key) in keys where contains(hash) { return key }
            return nil
        }
        for hash in depends {
            if let key = keys[hash] { return key }
        }
        return nil
    }

    private func contains(_ hash: UInt64) -> Bool {
        var low = 0, high = depends.count
        while low < high {
            let middle = (low + high) / 2
            if depends[middle] < hash { low = middle + 1 } else { high = middle }
        }
        return low < depends.count && depends[low] == hash
    }
}

/// A reader for LLVM's bitstream container, which `.swiftdeps` files use.
struct Bitstream {
    struct Record {
        var code: UInt64
        var operands: [UInt64]
        var blob: UnsafeBufferPointer<UInt8>?
    }

    private enum Operand {
        case literal(UInt64)
        case fixed(Int)
        case vbr(Int)
        case array
        case char6
        case blob
    }

    private let bytes: UnsafeBufferPointer<UInt8>
    private var bit: Int
    private let endBit: Int
    private var blockInfo: [UInt64: [[Operand]]] = [:]

    init(bytes: UnsafeBufferPointer<UInt8>, offset: Int) {
        self.bytes = bytes
        self.bit = offset * 8
        self.endBit = bytes.count * 8
    }

    private mutating func read(_ width: Int) throws -> UInt64 {
        guard width > 0 else { return 0 }
        guard bit + width <= endBit else { throw ZaprError("the bitstream ends early") }
        var value: UInt64 = 0
        var done = 0
        while done < width {
            let byte = bit >> 3, shift = bit & 7
            let take = min(8 - shift, width - done)
            let part = (UInt64(bytes[byte]) >> UInt64(shift)) & ((1 << UInt64(take)) - 1)
            value |= part << UInt64(done)
            done += take
            bit += take
        }
        return value
    }

    private mutating func readVBR(_ width: Int) throws -> UInt64 {
        let high: UInt64 = 1 << UInt64(width - 1)
        var value: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let piece = try read(width)
            value |= (piece & (high - 1)) << shift
            if piece & high == 0 { return value }
            shift += UInt64(width - 1)
            guard shift < 64 else { throw ZaprError("a number in the bitstream is too long") }
        }
    }

    private mutating func align32() {
        bit = (bit + 31) & ~31
    }

    private mutating func readAbbreviation() throws -> [Operand] {
        let count = Int(try readVBR(5))
        var operands: [Operand] = []
        var index = 0
        while index < count {
            index += 1
            if try read(1) == 1 {
                operands.append(.literal(try readVBR(8)))
                continue
            }
            switch try read(3) {
            case 1: operands.append(.fixed(Int(try readVBR(5))))
            case 2: operands.append(.vbr(Int(try readVBR(5))))
            case 3: operands.append(.array)
            case 4: operands.append(.char6)
            case 5: operands.append(.blob)
            default: throw ZaprError("the bitstream has an abbreviation zapr does not know")
            }
        }
        return operands
    }

    private mutating func readScalar(_ operand: Operand) throws -> UInt64 {
        switch operand {
        case .literal(let value): return value
        case .fixed(let width): return try read(width)
        case .vbr(let width): return try readVBR(width)
        case .char6: return try read(6)
        case .array, .blob: throw ZaprError("the bitstream has a malformed abbreviation")
        }
    }

    private mutating func readRecord(_ abbreviation: [Operand]) throws -> Record {
        var values: [UInt64] = []
        var blob: UnsafeBufferPointer<UInt8>?
        var index = 0
        while index < abbreviation.count {
            let operand = abbreviation[index]
            index += 1
            switch operand {
            case .array:
                guard index < abbreviation.count else { throw ZaprError("the bitstream has a malformed abbreviation") }
                let element = abbreviation[index]
                index += 1
                let count = Int(try readVBR(6))
                for _ in 0..<count { values.append(try readScalar(element)) }
            case .blob:
                let count = Int(try readVBR(6))
                align32()
                let start = bit >> 3
                guard start + count <= bytes.count else { throw ZaprError("the bitstream ends early") }
                blob = UnsafeBufferPointer(rebasing: bytes[start..<start + count])
                bit = (start + count) * 8
                align32()
            default:
                values.append(try readScalar(operand))
            }
        }
        guard let code = values.first else { throw ZaprError("the bitstream has an empty record") }
        return Record(code: code, operands: Array(values.dropFirst()), blob: blob)
    }

    /// Reads every block of the stream and calls `handle` for each record outside block-info
    /// blocks.
    mutating func readBlocks(_ handle: (Record) -> Void) throws {
        try readBlock(abbreviationWidth: 2, abbreviations: [], isBlockInfo: false, topLevel: true, handle)
    }

    private mutating func readBlock(
        abbreviationWidth: Int,
        abbreviations initial: [[Operand]],
        isBlockInfo: Bool,
        topLevel: Bool,
        _ handle: (Record) -> Void
    ) throws {
        var abbreviations = initial
        var blockInfoTarget: UInt64?
        while bit + abbreviationWidth <= endBit {
            let identifier = try read(abbreviationWidth)
            switch identifier {
            case 0: // The block ends.
                align32()
                return
            case 1: // A block starts.
                let blockID = try readVBR(8)
                let width = Int(try readVBR(4))
                align32()
                _ = try read(32) // the block's length in words
                try readBlock(
                    abbreviationWidth: width,
                    abbreviations: blockInfo[blockID] ?? [],
                    isBlockInfo: blockID == 0,
                    topLevel: false,
                    handle
                )
            case 2: // An abbreviation is defined.
                let abbreviation = try readAbbreviation()
                if isBlockInfo, let target = blockInfoTarget {
                    blockInfo[target, default: []].append(abbreviation)
                } else {
                    abbreviations.append(abbreviation)
                }
            case 3: // A record with no abbreviation.
                let code = try readVBR(6)
                let count = Int(try readVBR(6))
                var operands: [UInt64] = []
                operands.reserveCapacity(count)
                for _ in 0..<count { operands.append(try readVBR(6)) }
                if isBlockInfo {
                    if code == 1, let target = operands.first { blockInfoTarget = target }
                } else {
                    handle(Record(code: code, operands: operands, blob: nil))
                }
            default:
                let index = Int(identifier) - 4
                guard index < abbreviations.count else { throw ZaprError("the bitstream uses an abbreviation it did not define") }
                let record = try readRecord(abbreviations[index])
                if !isBlockInfo { handle(record) }
            }
        }
        if !topLevel { throw ZaprError("the bitstream ends inside a block") }
    }
}

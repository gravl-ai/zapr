import Foundation

/// Changes a recompiled object file so that its code names the app's types, not its own copies.
///
/// A file that declares a type carries that type's metadata, so a recompiled file brings a
/// second copy of the metadata into the app. The compiler writes the address of that copy
/// straight into the file's code, for example where a cast like `x as? Cell` compares a class
/// pointer. An object made by the app before the reload has the first copy's address, so the
/// cast would fail.
///
/// The rewriter finds each place where code takes the address of type metadata,
///
///     adrp x8, Metadata@PAGE
///     add  x8, x8, Metadata@PAGEOFF
///
/// and turns it into a load of that address from a slot:
///
///     adrp x8, Slot@PAGE
///     ldr  x8, [x8, Slot@PAGEOFF]
///
/// zapr's runtime fills each slot when the patch loads: with the address of the metadata the
/// app already has, or, for a type that is new, with the address of the patch's own.
public enum ObjectRewriter {
    public struct Result {
        /// The rewritten object file.
        public var object: Data
        /// The metadata symbols that now go through a slot.
        public var slots: [String]
        /// References that were left as they were, because they did not have the expected shape.
        public var skipped: Int
    }

    /// The name of the slot for a metadata symbol.
    public static func slotName(for symbol: String) -> String {
        "_zapr_slot$" + symbol.dropFirst()
    }

    /// Whether a symbol is the full metadata of a class, struct or enum (`...CMf`, `...VMf`, `...OMf`).
    static func isTypeMetadata(_ name: String) -> Bool {
        guard name.hasPrefix("_$s"), name.hasSuffix("Mf"), name.utf8.count > 6 else { return false }
        let kind = name.utf8[name.utf8.index(name.utf8.endIndex, offsetBy: -3)]
        return kind == UInt8(ascii: "C") || kind == UInt8(ascii: "V") || kind == UInt8(ascii: "O")
    }

    private static let machHeaderMagic: UInt32 = 0xfeed_facf
    private static let cpuTypeARM64: UInt32 = 0x0100_000c
    private static let relocationPage21: UInt32 = 3
    private static let relocationPageOffset12: UInt32 = 4
    private static let relocationAddend: UInt32 = 10

    /// Whether a symbol is the address point of a type's metadata (`...CN`, `...VN`, `...ON`):
    /// the name other files use for the metadata of a class, struct or enum.
    static func isTypeMetadataAddress(_ name: String) -> Bool {
        guard name.hasPrefix("_$s"), name.hasSuffix("N"), name.utf8.count > 5 else { return false }
        let kind = name.utf8[name.utf8.index(name.utf8.endIndex, offsetBy: -2)]
        return kind == UInt8(ascii: "C") || kind == UInt8(ascii: "V") || kind == UInt8(ascii: "O")
    }

    /// The metadata address points that an object file defines.
    public static func metadataDefinitions(in object: Data) -> Set<String> {
        var names = Set<String>()
        forEachSymbol(in: [UInt8](object), endingWith: UInt8(ascii: "N")) { name, isDefined in
            if isDefined, isTypeMetadataAddress(name) { names.insert(name) }
        }
        return names
    }

    /// The accessors of the global and static variables that an object file defines
    /// (`...vau`, "unsafeMutableAddressor"). Every read and write of such a variable goes
    /// through its accessor, which also runs the variable's initializer the first time.
    public static func globalAccessors(in object: Data) -> [String] {
        var names: [String] = []
        forEachSymbol(in: [UInt8](object), endingWith: UInt8(ascii: "u")) { name, isDefined in
            if isDefined, name.hasPrefix("_$s"), name.hasSuffix("vau") { names.append(name) }
        }
        return names
    }

    private static func forEachSymbol(in bytes: [UInt8], endingWith last: UInt8, _ body: (String, Bool) -> Void) {
        func u32(_ offset: Int) -> UInt32 {
            guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        guard bytes.count > 32, u32(0) == machHeaderMagic, u32(4) == cpuTypeARM64 else { return }
        var cursor = 32
        for _ in 0..<Int(u32(16)) {
            let command = u32(cursor), size = Int(u32(cursor + 4))
            guard size >= 8, cursor + size <= bytes.count else { return }
            if command == 0x2 {
                let symbolOffset = Int(u32(cursor + 8)), symbolCount = Int(u32(cursor + 12))
                let stringOffset = Int(u32(cursor + 16)), stringSize = Int(u32(cursor + 20))
                guard symbolOffset + symbolCount * 16 <= bytes.count, stringOffset + stringSize <= bytes.count else { return }
                for index in 0..<symbolCount {
                    let entry = symbolOffset + index * 16
                    let type = bytes[entry + 4]
                    guard type & 0xe0 == 0 else { continue }
                    let nameStart = stringOffset + Int(u32(entry))
                    guard nameStart < stringOffset + stringSize else { continue }
                    var nameEnd = nameStart
                    while nameEnd < bytes.count, bytes[nameEnd] != 0 { nameEnd += 1 }
                    guard nameEnd - nameStart > 5, bytes[nameEnd - 1] == last else { continue }
                    body(String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self), type & 0x0e == 0x0e)
                }
            }
            cursor += size
        }
    }

    /// Returns nil when the object has nothing to rewrite or is not an arm64 Mach-O object.
    ///
    /// - Parameter patchTypes: The metadata address points that the objects of the patch define
    ///   (`metadataDefinitions(in:)` of each). A reference from this object to one of them would
    ///   be resolved to the patch's copy when the patch is linked, so it goes through a slot too.
    public static func rewrite(_ original: Data, patchTypes: Set<String> = []) -> Result? {
        var bytes = [UInt8](original)
        func u32(_ offset: Int) -> UInt32 {
            guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
            return UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
        }
        func put32(_ value: UInt32, at offset: Int) {
            guard offset >= 0, offset + 4 <= bytes.count else { return }
            bytes[offset] = UInt8(truncatingIfNeeded: value)
            bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
            bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
            bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
        }
        guard bytes.count > 32, u32(0) == machHeaderMagic, u32(4) == cpuTypeARM64, u32(12) == 1 /* MH_OBJECT */ else { return nil }

        // Load commands: the text section, the symbol table, and the table's ranges.
        struct TextSection {
            var fileOffset = 0, size = 0, relocationOffset = 0, relocationCount = 0
        }
        var texts: [TextSection] = []
        var symtabCommand = -1, dysymtabCommand = -1
        var cursor = 32
        for _ in 0..<Int(u32(16)) {
            let command = u32(cursor), size = Int(u32(cursor + 4))
            guard size >= 8, cursor + size <= bytes.count else { return nil }
            if command == 0x19 { // LC_SEGMENT_64
                let sectionCount = Int(u32(cursor + 64))
                var section = cursor + 72
                for _ in 0..<sectionCount {
                    let name = String(decoding: bytes[section..<section + 16].prefix { $0 != 0 }, as: UTF8.self)
                    let segment = String(decoding: bytes[section + 16..<section + 32].prefix { $0 != 0 }, as: UTF8.self)
                    if segment == "__TEXT", name == "__text" {
                        texts.append(TextSection(
                            fileOffset: Int(u32(section + 48)),
                            size: Int(u32(section + 40)),
                            relocationOffset: Int(u32(section + 56)),
                            relocationCount: Int(u32(section + 60))
                        ))
                    }
                    section += 80
                }
            } else if command == 0x2 { // LC_SYMTAB
                symtabCommand = cursor
            } else if command == 0xb { // LC_DYSYMTAB
                dysymtabCommand = cursor
            }
            cursor += size
        }
        guard symtabCommand >= 0, dysymtabCommand >= 0, !texts.isEmpty else { return nil }
        let symbolOffset = Int(u32(symtabCommand + 8)), symbolCount = Int(u32(symtabCommand + 12))
        let stringOffset = Int(u32(symtabCommand + 16)), stringSize = Int(u32(symtabCommand + 20))
        guard symbolOffset + symbolCount * 16 <= bytes.count, stringOffset + stringSize <= bytes.count else { return nil }
        // New symbols are undefined, and undefined symbols must be the last range of the table.
        guard Int(u32(dysymtabCommand + 24)) + Int(u32(dysymtabCommand + 28)) == symbolCount else { return nil }

        // The metadata this object defines (`...Mf`), and the metadata of other objects of the
        // patch that it uses (`...N`, undefined here).
        var metadata: [Int: String] = [:]
        var foreign: [Int: String] = [:]
        for index in 0..<symbolCount {
            let entry = symbolOffset + index * 16
            let type = bytes[entry + 4]
            guard type & 0xe0 == 0 else { continue } // not a debug entry
            let isDefined = type & 0x0e == 0x0e
            let nameStart = stringOffset + Int(u32(entry))
            guard nameStart < stringOffset + stringSize else { continue }
            var nameEnd = nameStart
            while nameEnd < bytes.count, bytes[nameEnd] != 0 { nameEnd += 1 }
            guard nameEnd - nameStart > 5 else { continue }
            // Cheap tests first: how the name ends.
            if isDefined, bytes[nameEnd - 1] == UInt8(ascii: "f"), bytes[nameEnd - 2] == UInt8(ascii: "M") {
                let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self)
                if isTypeMetadata(name) { metadata[index] = name }
            } else if !isDefined, !patchTypes.isEmpty, bytes[nameEnd - 1] == UInt8(ascii: "N") {
                let name = String(decoding: bytes[nameStart..<nameEnd], as: UTF8.self)
                if patchTypes.contains(name) { foreign[index] = name }
            }
        }
        guard !metadata.isEmpty || !foreign.isEmpty else { return nil }

        var slotIndexes: [Int: Int] = [:] // metadata symbol -> its slot's symbol
        var slots: [String] = []
        var skipped = 0
        for text in texts {
            guard text.relocationOffset + text.relocationCount * 8 <= bytes.count, text.fileOffset + text.size <= bytes.count else { continue }
            struct Relocation {
                var entry: Int, address: Int, symbol: Int, type: UInt32, isExternal: Bool
            }
            var byAddress: [Int: [Relocation]] = [:]
            for index in 0..<text.relocationCount {
                let entry = text.relocationOffset + index * 8
                let info = u32(entry + 4)
                let relocation = Relocation(
                    entry: entry,
                    address: Int(Int32(bitPattern: u32(entry))),
                    symbol: Int(info & 0x00ff_ffff),
                    type: info >> 28,
                    isExternal: info & 0x0800_0000 != 0
                )
                byAddress[relocation.address, default: []].append(relocation)
            }
            // Another object's metadata is reached through the linker's table of addresses:
            //     adrp x8, Metadata@GOTPAGE ; ldr x8, [x8, Metadata@GOTPAGEOFF]
            // That is already a load from a slot, so only the slot changes: to zapr's own.
            for relocations in byAddress.values {
                for relocation in relocations where relocation.isExternal && (relocation.type == 5 || relocation.type == 6) {
                    guard let name = foreign[relocation.symbol] else { continue }
                    let slot: Int
                    if let existing = slotIndexes[relocation.symbol] {
                        slot = existing
                    } else {
                        slot = symbolCount + slots.count
                        slotIndexes[relocation.symbol] = slot
                        slots.append(name)
                    }
                    let info = u32(relocation.entry + 4)
                    let type = relocation.type == 5 ? relocationPage21 : relocationPageOffset12
                    put32((info & 0x0f00_0000) | (type << 28) | UInt32(slot), at: relocation.entry + 4)
                }
            }
            for (address, relocations) in byAddress {
                let pages = relocations.filter { $0.type == relocationPage21 && $0.isExternal && metadata[$0.symbol] != nil }
                guard let first = pages.first else { continue }
                let offsets = (byAddress[address + 4] ?? []).filter { $0.type == relocationPageOffset12 && $0.isExternal && $0.symbol == first.symbol }
                let hasAddend = (relocations + (byAddress[address + 4] ?? [])).contains { $0.type == relocationAddend }
                let adrp = u32(text.fileOffset + address), add = u32(text.fileOffset + address + 4)
                // adrp Xr, sym@PAGE ; add Xd, Xr, sym@PAGEOFF  (64-bit add of an immediate, no shift)
                let isPair = adrp & 0x9f00_0000 == 0x9000_0000 && add & 0xffc0_0000 == 0x9100_0000 && (add >> 5) & 0x1f == adrp & 0x1f
                guard !offsets.isEmpty, !hasAddend, isPair, address + 8 <= text.size, pages.allSatisfy({ $0.symbol == first.symbol }) else {
                    skipped += 1
                    continue
                }
                let slot: Int
                if let existing = slotIndexes[first.symbol] {
                    slot = existing
                } else {
                    slot = symbolCount + slots.count
                    slotIndexes[first.symbol] = slot
                    slots.append(metadata[first.symbol]!)
                }
                // ldr Xd, [Xr, #0]: the linker fills in the offset of the slot in its page.
                put32(0xf940_0000 | (add & 0x3ff), at: text.fileOffset + address + 4)
                for relocation in pages + offsets {
                    let info = u32(relocation.entry + 4)
                    put32((info & 0xff00_0000) | UInt32(slot), at: relocation.entry + 4)
                }
            }
        }
        guard !slots.isEmpty else { return nil }

        // A new symbol table and string table at the end of the file, with the slots added as
        // undefined symbols. The old tables stay where they are, unused.
        var symbols = Array(bytes[symbolOffset..<symbolOffset + symbolCount * 16])
        var strings = Array(bytes[stringOffset..<stringOffset + stringSize])
        for name in slots {
            let stringIndex = UInt32(strings.count)
            strings += Array(slotName(for: name).utf8) + [0]
            symbols += [UInt8(truncatingIfNeeded: stringIndex), UInt8(truncatingIfNeeded: stringIndex >> 8),
                        UInt8(truncatingIfNeeded: stringIndex >> 16), UInt8(truncatingIfNeeded: stringIndex >> 24)]
            symbols += [0x01, 0, 0, 0] // undefined and external; no section; no flags
            symbols += [UInt8](repeating: 0, count: 8)
        }
        while bytes.count % 8 != 0 { bytes.append(0) }
        let newSymbolOffset = bytes.count
        bytes += symbols
        let newStringOffset = bytes.count
        bytes += strings
        while bytes.count % 8 != 0 { bytes.append(0) }
        put32(UInt32(newSymbolOffset), at: symtabCommand + 8)
        put32(UInt32(symbolCount + slots.count), at: symtabCommand + 12)
        put32(UInt32(newStringOffset), at: symtabCommand + 16)
        put32(UInt32(strings.count), at: symtabCommand + 20)
        put32(u32(dysymtabCommand + 28) + UInt32(slots.count), at: dysymtabCommand + 28)
        return Result(object: Data(bytes), slots: slots, skipped: skipped)
    }

    /// Assembly for the slots of a patch, and for the tables that zapr's runtime reads from the
    /// patch: which symbol each slot stands for, and which global variables keep their value.
    ///
    /// - Parameter keptGlobals: Accessors of global variables that must go on using the storage
    ///   the app already has. See `Session.patch`.
    public static func slotsAssembly(for symbols: [String], keptGlobals: [String] = []) -> String {
        var lines = ["    .section __DATA,__data", "    .p2align 3"]
        for symbol in symbols {
            lines += ["    .globl \"\(slotName(for: symbol))\"", "    .private_extern \"\(slotName(for: symbol))\"", "\"\(slotName(for: symbol))\":", "    .quad 0"]
        }
        lines += ["    .section __DATA,__zapr_bind,regular,no_dead_strip", "    .p2align 3"]
        for (index, symbol) in symbols.enumerated() {
            lines += ["    .quad Lzapr_name_\(index)", "    .quad \"\(slotName(for: symbol))\""]
        }
        lines += ["    .section __DATA,__zapr_keep,regular,no_dead_strip", "    .p2align 3"]
        for index in keptGlobals.indices { lines.append("    .quad Lzapr_keep_\(index)") }
        lines += ["    .section __TEXT,__cstring,cstring_literals"]
        for (index, symbol) in symbols.enumerated() {
            lines += ["Lzapr_name_\(index):", "    .asciz \"\(symbol)\""]
        }
        for (index, symbol) in keptGlobals.enumerated() {
            lines += ["Lzapr_keep_\(index):", "    .asciz \"\(symbol)\""]
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

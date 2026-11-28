import Foundation

/// Valve binary KeyValues, used by Steam's per-account shortcuts.vdf.
enum BinaryVDFParser {
    static func parse(_ data: Data) throws -> [String: VDFValue] {
        var reader = Reader(data: data)
        return try reader.object(depth: 0)
    }

    private struct Reader {
        let data: Data
        var offset = 0

        mutating func object(depth: Int) throws -> [String: VDFValue] {
            guard depth <= 64 else { throw CartridgesError.message("Steam shortcuts nesting too deep") }
            var values: [String: VDFValue] = [:]
            while offset < data.count {
                let type = data[offset]; offset += 1
                if type == 0x08 || type == 0x0B { return values }
                let key = try cstring()
                values[key] = try value(type: type, depth: depth)
            }
            return values
        }

        private mutating func value(type: UInt8, depth: Int) throws -> VDFValue {
            switch type {
            case 0x00: return .object(try object(depth: depth + 1))
            case 0x01: return .string(try cstring())
            case 0x02: return .int(Int64(try int32()))
            // Unused scalar types are consumed but not stored.
            case 0x03, 0x04, 0x06: _ = try raw(count: 4); return .int(0)
            case 0x05: return .string(try wideString())
            case 0x07, 0x0A: return .int(Int64(bitPattern: try raw(count: 8)))
            default: throw CartridgesError.message("Unknown Steam shortcuts entry type \(type)")
            }
        }

        private mutating func cstring() throws -> String {
            var bytes: [UInt8] = []
            while offset < data.count {
                let byte = data[offset]; offset += 1
                if byte == 0 { return String(decoding: bytes, as: UTF8.self) }
                bytes.append(byte)
            }
            throw CartridgesError.message("Truncated Steam shortcuts string")
        }

        private mutating func wideString() throws -> String {
            var units: [UInt16] = []
            while offset + 2 <= data.count {
                let unit = UInt16(data[offset]) | UInt16(data[offset + 1]) << 8
                offset += 2
                if unit == 0 { break }
                units.append(unit)
            }
            guard offset <= data.count else { throw CartridgesError.message("Truncated Steam shortcuts string") }
            return String(utf16CodeUnits: units, count: units.count)
        }

        private mutating func int32() throws -> Int32 {
            Int32(bitPattern: UInt32(truncatingIfNeeded: try raw(count: 4)))
        }

        private mutating func raw(count: Int) throws -> UInt64 {
            guard count <= 8, offset + count <= data.count else {
                throw CartridgesError.message("Truncated Steam shortcuts file")
            }
            var value: UInt64 = 0
            for index in 0..<count { value |= UInt64(data[offset + index]) << (8 * index) }
            offset += count
            return value
        }
    }
}

/// Imports Steam "non-Steam shortcuts" as games; they share the steam source so launch stays steam://.
struct SteamShortcutScanner: Sendable {
    let root: URL
    init(root: URL) { self.root = root }

    func scan(existing: [String: Game]) -> [Game] {
        let manager = FileManager.default
        let userdata = root.appendingPathComponent("userdata")
        let names = (try? manager.contentsOfDirectory(atPath: userdata.path)) ?? []
        var seen = Set<String>()
        var games: [Game] = []
        for name in names.sorted() {
            let account = userdata.appendingPathComponent(name)
            let file = account.appendingPathComponent("config/shortcuts.vdf")
            // shortcuts.vdf is binary KeyValues; a failed parse means no usable shortcuts.
            guard isRegularFile(file, maxSize: 4 * 1024 * 1024),
                  let data = try? Data(contentsOf: file),
                  let document = try? BinaryVDFParser.parse(data),
                  let shortcuts = document.object("shortcuts") else { continue }
            let grid = account.appendingPathComponent("config/grid")
            let ordered = shortcuts.sorted { (Int($0.key) ?? Int.max) < (Int($1.key) ?? Int.max) }
            for (_, value) in ordered {
                guard let object = value.objectValue,
                      let rawAppID = int(object, "appid", "AppID", "appId") else { continue }
                let appid = UInt32(truncatingIfNeeded: rawAppID)
                guard appid != 0,
                      let name = string(object, "AppName", "appname"), !name.isEmpty,
                      int(object, "IsHidden", "isHidden") != 1 else { continue }
                if let exe = string(object, "Exe", "exe"), !exe.isEmpty {
                    var path = exe
                    if path.hasPrefix("\"") {
                        path = String(path.dropFirst().prefix { $0 != "\"" })
                    } else {
                        path = String(path.prefix { !$0.isWhitespace })
                    }
                    path = (path as NSString).expandingTildeInPath
                    if path.hasPrefix("/") && !manager.fileExists(atPath: path) { continue }
                }
                let id = "steam:shortcut-\(appid)"
                guard seen.insert(id).inserted else { continue }
                let old = existing[id]
                games.append(Game(id: id, title: old?.title ?? name, source: .steam, launchType: .steam,
                                  launchTarget: "steam://rungameid/\((UInt64(appid) << 32) | 0x02000000)",
                                  iconUrl: old?.iconUrl ?? iconURL(object: object, appid: appid, grid: grid),
                                  coverUrl: old?.coverUrl ?? gridImage(appid: appid, grid: grid,
                                                                        bases: ["\(appid)p", "\(appid)_hero", "\(appid)", "\(appid)_icon"]),
                                  hidden: old?.hidden ?? false,
                                  addedAt: old?.addedAt ?? Date().timeIntervalSince1970 * 1000,
                                  lastPlayedAt: old?.lastPlayedAt ?? int(object, "LastPlayTime", "lastPlayTime")
                                      .flatMap { $0 > 0 ? Double($0) * 1000 : nil }))
            }
        }
        return games
    }

    private func isRegularFile(_ url: URL, maxSize: Int) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return false }
        return size <= maxSize
    }

    private func string(_ object: [String: VDFValue], _ keys: String...) -> String? {
        for key in keys {
            if let value = object[key]?.stringValue, !value.isEmpty { return value }
        }
        return nil
    }

    private func int(_ object: [String: VDFValue], _ keys: String...) -> Int64? {
        for key in keys {
            if let value = object[key]?.intValue { return value }
        }
        return nil
    }

    private func iconURL(object: [String: VDFValue], appid: UInt32, grid: URL) -> String? {
        if let icon = string(object, "icon", "Icon"), !icon.isEmpty {
            if icon.contains("://") { return icon }
            let path = (icon as NSString).expandingTildeInPath
            // Steam defaults the icon field to the Exe itself; only image files are usable.
            let imageTypes: Set<String> = ["jpg", "jpeg", "png", "webp", "tga", "bmp", "icns"]
            guard path.hasPrefix("/"), imageTypes.contains((path as NSString).pathExtension.lowercased()) else { return nil }
            return URL(fileURLWithPath: path).absoluteString
        }
        return gridImage(appid: appid, grid: grid, bases: ["\(appid)_icon"])
    }

    private func gridImage(appid: UInt32, grid: URL, bases: [String]) -> String? {
        for base in bases {
            for ext in ["jpg", "png", "webp"] {
                let file = grid.appendingPathComponent("\(base).\(ext)")
                if FileManager.default.fileExists(atPath: file.path) { return file.absoluteString }
            }
        }
        return nil
    }
}

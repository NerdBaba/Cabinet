import XCTest
@testable import CartridgesSwift

final class SteamTests: XCTestCase {
    @MainActor
    func testSteamDiscoversInstalledGamesAcrossLibrariesWithCachedArt() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("SteamFixture-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let steam = home.appendingPathComponent("Library/Application Support/Steam")
        let external = home.appendingPathComponent("External Library")
        for library in [steam, external] {
            try FileManager.default.createDirectory(at: library.appendingPathComponent("steamapps/common/TestGame"), withIntermediateDirectories: true)
        }
        let folders = "\"libraryfolders\" { \"0\" { \"path\" \"\(steam.path)\" } \"1\" { \"path\" \"\(external.path)\" } }"
        try Data(folders.utf8).write(to: steam.appendingPathComponent("steamapps/libraryfolders.vdf"))
        try Data("\"AppState\" { \"appid\" \"123\" \"name\" \"Installed Game\" \"StateFlags\" \"4\" \"installdir\" \"TestGame\" \"LastPlayed\" \"1700000000\" }".utf8)
            .write(to: external.appendingPathComponent("steamapps/appmanifest_123.acf"))
        try Data("\"AppState\" { \"appid\" \"124\" \"name\" \"Downloading Game\" \"StateFlags\" \"1024\" \"installdir\" \"TestGame\" }".utf8)
            .write(to: steam.appendingPathComponent("steamapps/appmanifest_124.acf"))
        try FileManager.default.createDirectory(at: steam.appendingPathComponent("appcache/librarycache/123"), withIntermediateDirectories: true)
        let cover = steam.appendingPathComponent("appcache/librarycache/123/library_600x900.jpg")
        try Data([1, 2, 3]).write(to: cover)
        let artDirectory = home.appendingPathComponent("art")
        try FileManager.default.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let games = await GameScanner(art: ArtService(directory: artDirectory), home: home).scan(existing: [:])
        let found = games.filter { $0.source.rawValue == "steam" }
        XCTAssertEqual(found.count, 1, "Installed Steam games must be imported from external libraries; incomplete downloads excluded")
        XCTAssertEqual(found.first?.id, "steam:123")
        XCTAssertEqual(found.first?.title, "Installed Game")
        XCTAssertEqual(found.first?.launchTarget, "steam://rungameid/123")
        XCTAssertEqual(found.first?.lastPlayedAt, 1700000000000)
        XCTAssertEqual(found.first?.coverUrl, cover.absoluteString)
    }

    @MainActor
    func testSteamImportsNonSteamShortcuts() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("SteamShortcutFixture-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let steam = home.appendingPathComponent("Library/Application Support/Steam")
        let userdata = steam.appendingPathComponent("userdata/123456")
        try FileManager.default.createDirectory(at: userdata.appendingPathComponent("config"), withIntermediateDirectories: true)
        let exe = home.appendingPathComponent("ShortcutBin")
        try Data([0x7F]).write(to: exe)
        let grid = userdata.appendingPathComponent("config/grid")
        try FileManager.default.createDirectory(at: grid, withIntermediateDirectories: true)
        let cover = grid.appendingPathComponent("2853772086p.jpg")
        try Data([1, 2, 3]).write(to: cover)

        let visible: [UInt8] = vdfEntry(0x00, "0")
            + vdfEntry(0x02, "appid", vdfInt32(-1441195210))
            + vdfEntry(0x01, "AppName", vdfCString("Shortcut Game"))
            + vdfEntry(0x01, "Exe", vdfCString("\"\(exe.path)\""))
            + vdfEntry(0x02, "IsHidden", vdfInt32(0))
            + vdfEntry(0x02, "LastPlayTime", vdfInt32(1700000000)) + [0x08]
        let hidden: [UInt8] = vdfEntry(0x00, "1")
            + vdfEntry(0x02, "appid", vdfInt32(55))
            + vdfEntry(0x01, "AppName", vdfCString("Hidden Game"))
            + vdfEntry(0x02, "IsHidden", vdfInt32(1)) + [0x08]
        let missingExe: [UInt8] = vdfEntry(0x00, "2")
            + vdfEntry(0x02, "appid", vdfInt32(56))
            + vdfEntry(0x01, "AppName", vdfCString("Gone Game"))
            + vdfEntry(0x01, "Exe", vdfCString("\"/nonexistent/ShortcutBin\""))
            + vdfEntry(0x02, "IsHidden", vdfInt32(0)) + [0x08]
        let document = vdfEntry(0x00, "shortcuts") + visible + hidden + missingExe + [0x08]
        try Data(document).write(to: userdata.appendingPathComponent("config/shortcuts.vdf"))

        let artDirectory = home.appendingPathComponent("art")
        try FileManager.default.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let games = await GameScanner(art: ArtService(directory: artDirectory), home: home).scan(existing: [:])
        let found = games.filter { $0.source == .steam }
        XCTAssertEqual(found.count, 1, "Only the visible shortcut with an existing Exe should be imported")
        let game = try XCTUnwrap(found.first)
        XCTAssertEqual(game.id, "steam:shortcut-2853772086")
        XCTAssertEqual(game.title, "Shortcut Game")
        let expected = "steam://rungameid/\(String((UInt64(2853772086) << 32) | 0x02000000))"
        XCTAssertEqual(game.launchTarget, expected)
        XCTAssertFalse(game.launchTarget.contains("-1441195210"))
        XCTAssertEqual(game.coverUrl, cover.absoluteString)
        XCTAssertEqual(game.lastPlayedAt, 1700000000000)
    }
}

private func vdfEntry(_ type: UInt8, _ key: String, _ payload: [UInt8] = []) -> [UInt8] {
    [type] + Array(key.utf8) + [0] + payload
}
private func vdfCString(_ string: String) -> [UInt8] { Array(string.utf8) + [0] }
private func vdfInt32(_ value: Int32) -> [UInt8] {
    var little = value.littleEndian
    return withUnsafeBytes(of: &little) { Array($0) }
}

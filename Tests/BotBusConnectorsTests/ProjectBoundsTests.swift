import Foundation
import XCTest
@testable import BotBusConnectors

/// 「自动修改文件」放行的范围：放宽一点就等于替用户点了批准，所以逐条钉住。
final class ProjectBoundsTests: XCTestCase {
    private func makeProject() throws -> (root: URL, project: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bounds-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("app", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app-old"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, project)
    }

    func testFilesInsideTheProjectAreAllowed() throws {
        let (_, project) = try makeProject()
        for path in ["src/a.swift", "new/deep/b.txt", ".botbus/work/one/notes.md", "team/a.txt", ".botbus/teams.txt", project.appendingPathComponent("c.txt").path] {
            XCTAssertTrue(ProjectBounds.allowsEdit(of: path, in: project.path), path)
        }
    }

    func testAnythingElseStillAsks() throws {
        let (root, project) = try makeProject()
        let outside = [root.appendingPathComponent("x.txt").path, root.appendingPathComponent("app-old/x.txt").path,
                       "../x.txt", "src/../../x.txt", project.path, "/etc/hosts",
                       ".git/hooks/pre-commit", "src/.GIT/config", ".claude/settings.json", ".codex/config.toml",
                       ".botbus/team/team.json", ".BotBus/Team/x.md", "sub/.botbus/team/x"]
        for path in outside { XCTAssertFalse(ProjectBounds.allowsEdit(of: path, in: project.path), path) }
        XCTAssertFalse(ProjectBounds.allowsEdit(of: "a.txt", in: ""))
    }

    func testLinksLeadingOutsideAreNotInside() throws {
        let (root, project) = try makeProject()
        let files = FileManager.default
        try files.createSymbolicLink(at: project.appendingPathComponent("out"), withDestinationURL: root.appendingPathComponent("app-old"))
        try files.createSymbolicLink(at: project.appendingPathComponent("broken"), withDestinationURL: root.appendingPathComponent("gone"))
        XCTAssertFalse(ProjectBounds.allowsEdit(of: "out/new.txt", in: project.path))
        XCTAssertFalse(ProjectBounds.allowsEdit(of: "broken", in: project.path), "写断掉的链接会写到外面去")
        XCTAssertFalse(ProjectBounds.allowsEdit(of: "a.txt", in: project.appendingPathComponent("broken").path))
        // 从链接进项目：两边都解开，还是同一个地方。
        let alias = root.appendingPathComponent("alias")
        try files.createSymbolicLink(at: alias, withDestinationURL: project)
        XCTAssertTrue(ProjectBounds.allowsEdit(of: project.appendingPathComponent("src/a.swift").path, in: alias.path))
    }
}

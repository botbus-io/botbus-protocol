import XCTest
@testable import BotBusProtocol

/// 协议 3.13 的团队看板：开集、派生规则、大小上限与看板命令的字段校验。JSON 往返在 `FixtureRoundTripTests`。
final class TeamBoardTests: XCTestCase {
    private func card(_ id: String, _ state: TeamBoard.Card.State = .todo, text: String = "", batons: Int = 0) -> TeamBoard.Card {
        TeamBoard.Card(
            id: id, revision: "r-\(id)", title: text, goal: text, flow: "f", steps: ["a", "b"], state: state,
            wait: state == .waiting ? .init(.failed, detail: text) : nil,
            result: .init(outcome: .done, summary: text),
            batons: (0..<batons).map {
                .init(step: 0, member: "a", attempt: $0 + 1, taskId: "claude:\(UUID().uuidString.lowercased())",
                      startedAt: "2026-12-27T00:00:00Z", endedAt: "2026-12-27T00:00:00Z")
            },
            updatedAt: "2026-12-27T00:00:00Z")
    }

    private func board(_ cards: [TeamBoard.Card], brief: String? = nil) -> TeamBoard {
        TeamBoard(name: "队", enabled: true, members: [.init(id: "a", name: "甲")], flows: [.init(id: "f", name: "流程", steps: ["a", "b"])],
                  cards: cards, brief: brief.map { .init(text: $0, createdAt: "2026-12-27T00:00:00Z") })
    }

    // MARK: - 开集与派生

    func testUnknownValuesSurviveInsteadOfRejectingTheSnapshot() throws {
        let json = Data(#"{"cards":[{"actions":["handOff","teleport"],"batons":[],"flow":"f","goal":"","id":"c","result":{"outcome":"partial","summary":""},"revision":"r","state":"archived","stepIndex":0,"steps":[],"title":"t","updatedAt":"2026-12-27T00:00:00Z","wait":{"kind":"diskFull"}}],"enabled":true,"flows":[],"members":[],"name":"队","pause":{"kind":"holiday"}}"#.utf8)
        let board = try ProtocolJSON.decoder().decode(TeamBoard.self, from: json)
        XCTAssertEqual(board.pause?.kind, .unknown("holiday"))
        XCTAssertEqual(board.cards[0].state, .unknown("archived"))
        XCTAssertEqual(board.cards[0].column, .running)
        XCTAssertEqual(board.cards[0].wait?.kind, .unknown("diskFull"))
        XCTAssertEqual(board.cards[0].actions, [.handOff, .unknown("teleport")])
        XCTAssertEqual(try ProtocolJSON.encoder().encode(board), json)
    }

    func testPauseKindsRoundTrip() throws {
        let kinds: [(TeamBoard.Pause.Kind, String)] = [
            (.manual, "manual"), (.usageLimit, "usageLimit"), (.notSignedIn, "notSignedIn"),
            (.signInExpired, "signInExpired"), (.teamChanged, "teamChanged"),
        ]
        for (kind, raw) in kinds {
            XCTAssertEqual(kind.rawValue, raw)
            XCTAssertEqual(TeamBoard.Pause.Kind(rawValue: raw), kind)
        }
        let fixture = FixtureRoundTripTests.fixturesDir.appendingPathComponent("plain/snapshot-team-board.json")
        let snapshot = try ProtocolJSON.decoder().decode(Snapshot.self, from: Data(contentsOf: fixture))
        XCTAssertEqual(snapshot.projects.map { $0.board?.pause?.kind }, [nil, .usageLimit, nil, .teamChanged])
    }

    func testLastStepAndNextMember() {
        var card = card("c", .waiting)
        XCTAssertFalse(card.isLastStep)
        XCTAssertEqual(card.nextMember, "b")
        card.stepIndex = 1
        XCTAssertTrue(card.isLastStep)
        XCTAssertNil(card.nextMember)
        card.steps = []
        card.stepIndex = 0
        XCTAssertFalse(card.isLastStep, "还没开始的卡片没有步骤，不能当成最后一步")
    }

    // MARK: - 大小

    func testSmallBoardIsSentUntouched() {
        let small = board([card("1", .waiting, text: "短"), card("2")], brief: "简报")
        XCTAssertEqual(small.fitted(), small)
    }

    func testTextIsClippedAndOldBatonsDropped() throws {
        let long = String(repeating: "长", count: 5000)
        let fitted = try XCTUnwrap(board([card("1", .waiting, text: long, batons: 30)], brief: long).fitted())
        let only = fitted.cards[0]
        XCTAssertEqual(only.title.count, TeamBoard.titleLimit)
        XCTAssertTrue(only.title.hasSuffix("…"))
        XCTAssertEqual(only.goal.count, TeamBoard.goalLimit)
        XCTAssertEqual(only.wait?.detail?.count, TeamBoard.waitDetailLimit)
        XCTAssertEqual(only.result?.summary.count, TeamBoard.resultSummaryLimit)
        XCTAssertEqual(fitted.brief?.text.count, TeamBoard.briefLimit)
        XCTAssertEqual(only.batons.map(\.attempt), Array(19...30), "留最近的几棒")
    }

    /// 一个「字」可以带几百个组合符号：只数字数的话，一张卡片就能把整份看板撑满。
    func testClippingAlsoBoundsBytes() {
        let heavy = String(repeating: "e" + String(repeating: "\u{301}", count: 200), count: 50)
        XCTAssertLessThanOrEqual(TeamBoard.clipped(heavy, 80).utf8.count, 80 * 4)
    }

    func testWaitingCardsWinWhenSpaceRunsOut() throws {
        let text = String(repeating: "长", count: 300)
        let cards = (0..<50).map { card("todo-\($0)", .todo, text: text, batons: 12) }
            + (0..<5).map { card("wait-\($0)", .waiting, text: text, batons: 12) }
            + (0..<30).map { card("done-\($0)", .done, text: text, batons: 12) }
        let fitted = try XCTUnwrap(board(cards).fitted())
        XCTAssertLessThanOrEqual(TeamBoard.encodedSize(fitted), TeamBoard.maxBytes)
        XCTAssertEqual(fitted.cards.filter { $0.column == .waiting }.count, 5)
        let todo = fitted.cards.filter { $0.column == .todo }.map(\.id)
        XCTAssertEqual(todo, (0..<todo.count).map { "todo-\($0)" }, "丢的是排在后面的")
        XCTAssertEqual(fitted.omittedCards, 50 - todo.count, "「完成」列没发的不算进去")
        XCTAssertTrue(fitted.cards.allSatisfy { $0.column != .done })
    }

    func testDoneColumnKeepsTheMostRecentOnly() throws {
        let fitted = try XCTUnwrap(board((0..<40).map { card("\($0)", .done) }).fitted())
        XCTAssertEqual(fitted.cards.map(\.id), (0..<TeamBoard.maxDoneCards).map(String.init))
        XCTAssertNil(fitted.omittedCards)
    }

    func testBriefGoesBeforeTheBoardDoes() throws {
        let withBrief = board([], brief: String(repeating: "长", count: 1000))
        let bare = TeamBoard.encodedSize(board([]))
        XCTAssertNil(try XCTUnwrap(withBrief.fitted(maxBytes: bare + 100)).brief)
        XCTAssertNil(withBrief.fitted(maxBytes: bare - 1), "团队本身都放不下就不带看板")
    }

    /// `PROTOCOL.md`「团队看板」写的数：最坏情况密封后占 Relay 各上限多少。改上限时这里与文档一起改。
    func testWorstCaseFitsRelayLimits() throws {
        // 控制字符在 JSON 里一个字节变六个，是最占地方的写法。
        let text = String(repeating: "\u{1}", count: 2000)
        let full = board((0..<200).map { card("\($0)", $0 % 2 == 0 ? .waiting : .todo, text: text, batons: 40) }, brief: text)
        let boards = TeamBoard.fitted(Array(repeating: full, count: 30))
        XCTAssertEqual(boards.compactMap { $0 }.count, 30)
        let total = boards.reduce(0) { $0 + TeamBoard.encodedSize($1) }
        XCTAssertLessThanOrEqual(total, TeamBoard.maxTotalBytes)

        let one = try XCTUnwrap(full.fitted())
        XCTAssertGreaterThanOrEqual(one.cards.count, 4, "每张都写满也放得下几张")

        // 信封：1 + 12 + 16 字节，再 base64url。
        let sealed = (TeamBoard.maxTotalBytes + 29 + 2) / 3 * 4
        XCTAssertLessThanOrEqual(sealed, 129 * 1024)
        XCTAssertLessThanOrEqual(sealed * 4, 516 * 1024, "推送帧上限 512 KiB 的四分之一左右")
    }

    func testBoardsShareTheBudgetAndLeftoversFlowOn() {
        let text = String(repeating: "长", count: 300)
        let big = board((0..<60).map { card("\($0)", .waiting, text: text, batons: 12) })
        let small = board([card("s")])
        // 大的排在哪都一样：小的先拿够，剩下的全给它。
        for position in 0...4 {
            var boards = Array(repeating: small, count: 4)
            boards.insert(big, at: position)
            let fitted = TeamBoard.fitted(boards)
            XCTAssertEqual(fitted[position], big.fitted(), "大的排第 \(position) 时没拿到小的剩下的")
            XCTAssertEqual(fitted.enumerated().filter { $0.offset != position }.map(\.element), Array(repeating: small, count: 4))
        }
    }

    func testBoardsOverTheBudgetStayWithinItAndKeepTheirPlaces() {
        let text = String(repeating: "长", count: 300)
        func named(_ name: String, _ count: Int) -> TeamBoard {
            var board = board((0..<count).map { card("\($0)", .waiting, text: text, batons: 12) })
            board.name = name
            return board
        }
        var hopeless = board([])
        hopeless.members = (0..<2000).map { .init(id: "\($0)", name: "成员成员成员成员") }
        let boards = [named("甲", 60), named("乙", 2), hopeless, named("丙", 60), named("丁", 60)]
        let fitted = TeamBoard.fitted(boards)
        XCTAssertEqual(fitted.map { $0?.name }, ["甲", "乙", nil, "丙", "丁"])
        XCTAssertEqual(fitted[1], boards[1].fitted())
        let total = fitted.compactMap { $0 }.reduce(0) { $0 + TeamBoard.encodedSize($1) }
        XCTAssertLessThanOrEqual(total, TeamBoard.maxTotalBytes)
        XCTAssertGreaterThan(total, TeamBoard.maxTotalBytes * 9 / 10, "放不下的那份不占名额")
        XCTAssertEqual(TeamBoard.fitted(boards), fitted, "同样的输入同样的输出，快照才不会来回变")
        XCTAssertEqual(TeamBoard.fitted([]), [])
    }

    // MARK: - 推送

    func testNoticeStaysSmallEnoughForAPush() throws {
        let long = String(repeating: "长", count: 500)
        let notice = TeamCardNotice(projectPath: "/p", cardId: "c", title: long, wait: .init(.failed, detail: long))
        let fitted = try XCTUnwrap(notice.fitted)
        XCTAssertLessThanOrEqual(TeamBoard.encodedSize(fitted), TeamCardNotice.maxBytes)
        XCTAssertEqual(fitted.wait, .init(.failed))
        XCTAssertNil(TeamCardNotice(projectPath: long, cardId: "c", title: "t", wait: .init(.failed)).fitted)
        let small = TeamCardNotice(projectPath: "/p", cardId: "c", title: "t", wait: .init(.failed, detail: "d"))
        XCTAssertEqual(small.fitted, small)
    }

    func testPauseNoticeStaysSmallEnoughForAPush() throws {
        let long = String(repeating: "长", count: 500)
        let fitted = try XCTUnwrap(TeamPauseNotice(projectPath: "/p", name: long, pause: .init(.usageLimit, detail: long)).fitted)
        XCTAssertLessThanOrEqual(TeamBoard.encodedSize(fitted), TeamCardNotice.maxBytes)
        XCTAssertEqual(fitted.pause, .init(.usageLimit))
        XCTAssertNil(TeamPauseNotice(projectPath: long, name: "队", pause: .init(.usageLimit)).fitted)
        let small = TeamPauseNotice(projectPath: "/p", name: "队", pause: .init(.usageLimit, detail: "d"))
        XCTAssertEqual(small.fitted, small)
    }

    func testTeamNotificationsUseACategoryOldPhonesKnow() {
        XCTAssertEqual(Notify.Kind(rawValue: "teamPause"), .teamPause)
        XCTAssertEqual(Notify.Kind.teamPause.category, .taskInput)
        XCTAssertEqual(Notify.Kind(rawValue: "teamCard"), .teamCard)
        XCTAssertEqual(Notify.Kind.teamCard.category, .taskInput)
    }

    // MARK: - 命令

    func testBuildersRoundTripWithTheRevisionThePhoneSaw() throws {
        let card = card("c", .waiting)
        let actions: [Command.TeamAction] = [
            .handOff(card, projectPath: "/p"), .sendBack(card, reason: "太慢", projectPath: "/p"),
            .start(card, projectPath: "/p"), .stop(card, projectPath: "/p"),
            .createCard(.init(title: "t", goal: "", flow: "f"), projectPath: "/p"), .setPaused(true, projectPath: "/p"),
        ]
        XCTAssertEqual(actions.map(\.action), Command.TeamAction.Action.allCases)
        XCTAssertEqual(actions.map(\.revision), ["r-c", "r-c", "r-c", "r-c", nil, nil])
        for action in actions {
            let data = try ProtocolJSON.encoder().encode(action)
            XCTAssertEqual(try ProtocolJSON.decoder().decode(Command.TeamAction.self, from: data), action)
        }
    }

    func testEachActionTakesExactlyItsOwnFields() {
        func accepts(_ json: String) -> Bool {
            (try? ProtocolJSON.decoder().decode(Command.TeamAction.self, from: Data(#"{"projectPath":"/p",\#(json)}"#.utf8))) != nil
        }
        XCTAssertTrue(accepts(#""action":"stop","cardId":"c","revision":"r""#))
        for bad in [
            #""action":"stop","cardId":"c""#, // 没说看到的是哪一版
            #""action":"stop","cardId":"c","revision":"""#,
            #""action":"stop","cardId":"c","revision":"r","reason":"x""#,
            #""action":"sendBack","cardId":"c","revision":"r""#,
            #""action":"sendBack","cardId":"c","revision":"r","reason":"  ""#,
            #""action":"createCard""#,
            #""action":"createCard","card":{"title":" ","goal":"","flow":"f"}"#,
            #""action":"createCard","card":{"title":"t","goal":"","flow":""}"#,
            #""action":"setPaused""#,
            #""action":"setPaused","paused":true,"cardId":"c","revision":"r""#,
            // 只能在电脑上做的事，协议里没有。
            #""action":"retry","cardId":"c","revision":"r""#,
            #""action":"reassign","cardId":"c","revision":"r""#,
            #""action":"setAutomatic""#,
        ] {
            XCTAssertFalse(accepts(bad), bad)
        }
        XCTAssertFalse(Command.TeamAction.isValidReason(String(repeating: "长", count: 1001)))
        XCTAssertFalse(Command.TeamAction.NewCard(title: "t", goal: String(repeating: "长", count: 2001), flow: "f").isValid)
    }

    /// Relay 对整条命令限 16 KiB（含 base64）：写满的新建卡片与退回也要过得去。
    func testLongestCommandsFitTheRelayLimit() throws {
        let sealer = try Sealer(pairKey: PairKey(root: Data(repeating: 7, count: 32)), purpose: .content)
        let path = "/" + String(repeating: "p", count: 1000)
        let emoji = String(repeating: "😀", count: 2000)
        let actions: [Command.TeamAction] = [
            .createCard(.init(title: String(emoji.prefix(80)), goal: emoji, flow: "f"), projectPath: path),
            .sendBack(card("c"), reason: String(emoji.prefix(1000)), projectPath: path),
        ]
        for action in actions {
            let command = Command.teamAction(action, createdAt: "2026-12-27T00:00:00Z", agentId: "hV3nQ7pLxK2mR8sTfW4bZQ")
            let sealed = try SealedCommand(sealing: command, sealer: sealer)
            XCTAssertLessThanOrEqual(try ProtocolJSON.encoder().encode(sealed).count, 16 * 1024)
        }
    }
}

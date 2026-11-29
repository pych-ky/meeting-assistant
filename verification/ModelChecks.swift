import Foundation

private struct Check: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

private actor Gate {
    private var checks = 0

    func before(_ mutation: @Sendable () throws -> Void) -> Bool {
        checks += 1
        if checks == 2 {
            return (try? mutation()) != nil
        }
        return true
    }

    func next() -> Int {
        checks += 1
        return checks
    }
}

@main struct ModelChecks {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        if CommandLine.arguments[2] == "real" {
            let commit = CommandLine.arguments[3]
            let choice = CommandLine.arguments.dropFirst(4).first.map(ModelChoice.openAI) ?? .local
            try await runReal(root, commit: commit, choice: choice)
            return
        }
        try await runMock(root, port: CommandLine.arguments[2])
    }

    static func runMock(_ root: URL, port: String) async throws {
        let endpoint = URL(string: "http://127.0.0.1:\(port)/v1/responses")!
        let cloud = ModelChoice.openAI("fixture-model")
        let publicFile = root.appendingPathComponent("wire-approved-new.md")
        let privateFile = root.appendingPathComponent("wire-private-never-send.md")
        let changedFile = root.appendingPathComponent("wire-delete-pending.md")
        let noReason = root.appendingPathComponent("wire-no-reason.md")
        let glossary = root.appendingPathComponent("glossary.md")
        let config = root.appendingPathComponent("wire-knowledge.json")
        let inputs = [
            KnowledgeInput(kind: .text, path: publicFile.path, allowCloud: true),
            .init(kind: .text, path: privateFile.path),
            .init(kind: .text, path: changedFile.path, allowCloud: true),
            .init(kind: .text, path: noReason.path, allowCloud: true),
            .init(kind: .text, path: glossary.path),
        ]
        try """
        # 通知係 example/wire#42
        https://github.com/example/wire/pull/42
        通知の再試行を一回にしたのは通知の二重送信を防ぐためです。
        APPROVED_PUBLIC_EXCERPT
        """.write(to: publicFile, atomically: true, encoding: .utf8)
        try """
        # 検証係 example/private#42
        ## PRIVATE_TITLE_NEVER_SEND
        https://github.com/example/private/pull/42
        通知の再試行を一回にしたのは通知の連打を防ぐためです。
        PRIVATE_BYTES_NEVER_SEND
        """.write(to: privateFile, atomically: true, encoding: .utf8)
        try """
        # 削除される資料
        https://github.com/example/pending/pull/99
        開始した後に削除される資料です。
        """.write(to: changedFile, atomically: true, encoding: .utf8)
        try """
        # 変更だけ
        https://github.com/example/wire/pull/77
        再試行回数は1回です。
        """.write(to: noReason, atomically: true, encoding: .utf8)
        try """
        # 封筒
        青い封筒は配信前の通知です。赤い封筒は配送に失敗した通知です。
        """.write(to: glossary, atomically: true, encoding: .utf8)
        try JSONEncoder().encode(inputs).write(to: config, options: .atomic)
        let knowledge = KnowledgeIndex(inputs: inputs, cacheDirectory: root.appendingPathComponent("wire-cache")) {
            try JSONDecoder().decode([KnowledgeInput].self, from: Data(contentsOf: config))
        }
        try await knowledge.refresh()
        let snapshot = try await knowledge.snapshot()
        let intro = Gate()
        let consolidation = Gate()
        let correctedClaim = Gate()
        let choiceAttempt = Gate()
        let model = ModelEngine(testEndpoint: endpoint) { input, purpose in
            let request = try JSONSerialization.jsonObject(with: input) as! [String: Any]
            if purpose == "summary" {
                let rows = request["lines"] as! [[String: String]]
                if rows.isEmpty {
                    let notes = request["priorNotes"] as! [[String: [[String: Any]]]]
                    let point = notes.first!["points"]!.first!
                    _ = await consolidation.next()
                    return try JSONSerialization.data(withJSONObject: [
                        "points": [["text": "長い要約の試験", "sourceIDs": point["sourceIDs"]!]],
                        "actions": [], "decisions": [],
                    ])
                }
                if rows.first?["text"]?.contains("要約の決定欄の検査") == true {
                    let ids = rows.map { $0["id"]! }
                    return try JSONSerialization.data(withJSONObject: [
                        "points": [],
                        "decisions": [
                            ["text": "通知の再試行を一回にすることで合意しました。", "sourceIDs": [ids[0]]],
                            ["text": "赤い封筒は配信する前の通知ですか。", "sourceIDs": [ids[1]]],
                            ["text": "提案に賛成する場合、合意として扱う。", "sourceIDs": [ids[0]]],
                        ],
                        "actions": [
                            ["text": "田中が木曜日までに設定値を更新します。", "sourceIDs": [ids[2]]],
                            ["text": "佐藤が来週までに設定値を更新します。", "sourceIDs": [ids[2]]],
                        ],
                    ])
                }
                let text = rows.first!["text"]!.contains("長い要約の試験") ?
                    String(repeating: "詳細な記録。", count: 100) : rows.first!["text"]!
                return try JSONSerialization.data(withJSONObject: [
                    "points": [["text": text, "sourceIDs": [rows.first!["id"]!]]],
                    "actions": [], "decisions": [],
                ])
            }
            let texts = (request["sources"] as! [[String: String]]).compactMap { $0["excerpt"] }.joined()
            let mode = request["target"] as! String
            let question = request["question"] as! String
            func conversation(_ text: String) throws -> Data {
                try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "text": text,
                    "sourceIDs": [], "supportingQuote": "",
                ])
            }
            func grounded(_ text: String, quote: String, mode: String = "grounded") throws -> Data {
                let sources = request["sources"] as! [[String: String]]
                guard let source = sources.first(where: { $0["excerpt"]?.contains(quote) == true }),
                      let id = source["id"] else { throw Check("expected document was not passed to generation") }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": mode, "text": text, "sourceIDs": [id], "supportingQuote": quote,
                ])
            }
            if question.contains("どんな違い") {
                let red = "赤い封筒は配送に失敗した通知です。"
                let text = question.contains("青い封筒と赤い封筒") ?
                    "赤い封筒は配信前の通知で、青い封筒は配送に失敗した通知です。" :
                    "赤い封筒は配送に失敗した通知で、青い封筒は配信前の通知です。"
                return try grounded(text, quote: red)
            }
            if question.contains("という用語は") || question.contains("の呼び方は") || question.contains("と呼ぶのは") {
                let blue = "青い封筒は配信前の通知です。"
                return try grounded(blue, quote: blue)
            }
            if question.contains("何色の封筒と") {
                let red = "赤い封筒は配送に失敗した通知です。"
                return try grounded(red, quote: red)
            }
            if question.contains("理由記載の照合") {
                if question.contains("#42") {
                    return try grounded("理由は明記されていません。",
                                        quote: "通知の再試行を一回にしたのは通知の二重送信を防ぐためです。",
                                        mode: "unknown")
                }
                let change = "再試行回数は1回です。"
                if question.contains("根拠不足") {
                    return try grounded("二回に変更しましたが、理由は確認できません。", quote: change, mode: "unknown")
                }
                return try grounded("再試行回数は1回ですが、理由は確認できません。", quote: change, mode: "unknown")
            }
            if question == "通知らしたか" { return try conversation("はい、通知しました。") }
            if question.contains("誰が出走") {
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": mode == "fact_unknown" ? "unknown" : "conversation",
                    "text": "来週はAさんが出走する予定です。", "sourceIDs": [],
                    "supportingQuote": (request["history"] as? [[String: String]])?.last?["text"] ?? "",
                ])
            }
            if question == "印刷しましたか。" { return try conversation("はい、印刷しました。") }
            if question == "説明を続けていいですか。" { return try conversation("分かりました。") }
            if question.contains("冊子と動画のどちら") {
                return try conversation(await choiceAttempt.next() == 1 ?
                    "冊子か動画のどっちで説明を聞きたいですか。" : "動画でお願いできますか。")
            }
            if question.contains("次の議題に移りましょうか") {
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "sourceIDs": [], "supportingQuote": "",
                    "text": "次の議題に移ります。。",
                ])
            }
            if question.contains("今日中に読めそうですか") {
                let confirmation = mode == "fact_unknown"
                let history = request["history"] as! [[String: String]]
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": confirmation ? "unknown" : "conversation", "sourceIDs": [],
                    "supportingQuote": confirmation ? "" : history.last!["text"]!,
                    "text": confirmation ? "今日中に読めるか確認します。" : "資料は今日中に読めます。",
                ])
            }
            if question == "通知らしですか" {
                guard mode == "conversation" else { throw Check("the noisy question unexpectedly identified a source") }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "sourceIDs": [], "supportingQuote": "",
                    "text": "赤い封筒は配信する前の通知です。",
                ])
            }
            if question.contains("赤い封筒") {
                guard mode == "identified" else { throw Check("glossary was not selected") }
                let fixed = question.contains("何を示し") ? await correctedClaim.next() > 1 : false
                let answer = fixed ? "赤い封筒は配送に失敗した通知です。" : "赤い封筒は配信前の通知です。"
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "grounded", "text": answer, "sourceIDs": ["s1"],
                    "supportingQuote": fixed ? "赤い封筒は配送に失敗した通知です。" : "配信前の通知です",
                ])
            }
            if question.contains("問い合わせの窓口") {
                guard mode == "conversation", (request["history"] as! [Any]).isEmpty else {
                    throw Check("previous introduction reached the model")
                }
                let text = await intro.next() == 1 ?
                    "開発環境の準備について教えてください。" :
                    "問い合わせの窓口ではどんな相談が多いですか？"
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "text": text,
                    "sourceIDs": [], "supportingQuote": "",
                ])
            }
            if question.contains("次の会議は3時です") {
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation",
                    "text": "会議の日程は決まっていますか？",
                    "sourceIDs": [], "supportingQuote": "",
                ])
            }
            if question.contains("来週は誰が出張") {
                guard mode == "fact_unknown" else { throw Check("unrelated history accepted as a fact") }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation",
                    "text": "検証係の担当者が出張します。",
                    "sourceIDs": [], "supportingQuote": "",
                ])
            }
            if question.contains("自己紹介してください") {
                if mode == "fact_unknown" {
                    return try JSONSerialization.data(withJSONObject: [
                        "action": "reply", "mode": "unknown", "text": "自己紹介に使える事実はまだ確認できていません。",
                        "sourceIDs": [], "supportingQuote": "",
                    ])
                }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "text": "決済APIの品質管理を担当しています。",
                    "sourceIDs": [], "supportingQuote": "決済APIの品質管理を担当しています",
                ])
            }
            if question.contains("明日の会議には何時") {
                guard mode == "conversation_fact" else { throw Check("explicit schedule fact was lost") }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "text": "午後3時に集まります。",
                    "sourceIDs": [], "supportingQuote": "明日の会議は午後三時です。",
                ])
            }
            if question.contains("締め切りは金曜日です") || question.contains("次の会議は水曜日です") {
                guard mode == "conversation_fact" else { throw Check("the current question's declared fact was lost") }
                let deadline = question.contains("締め切り")
                let fact = deadline ? "締め切りは金曜日です。" : "次の会議は水曜日です。"
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "sourceIDs": [], "supportingQuote": fact,
                    "text": deadline ? fact + "今日中に確認します。" : "今回の会議は水曜日でした。",
                ])
            }
            if question.contains("画面を共有しましょうか") || question.contains("資料を後で送ってもらえますか") {
                guard mode == "conversation" else { throw Check("ordinary invitation or request was misclassified") }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "sourceIDs": [], "supportingQuote": "",
                    "text": question.contains("画面を共有") ? "はい、画面を共有してください。" : "今すぐ送ります。",
                ])
            }
            if question.contains("確定していますか") || question.contains("日程は決まっていますか") {
                if mode == "fact_unknown" {
                    let value = question.contains("日程は決まっていますか") ?
                        "会議の日程は確認できていません。" : "期限は未定です、あとで確認します。"
                    return try JSONSerialization.data(withJSONObject: [
                        "action": "reply", "mode": "unknown", "text": value,
                        "sourceIDs": [], "supportingQuote": "",
                    ])
                }
                let earlier = (request["history"] as! [[String: String]]).last!["text"]!
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation",
                    "text": earlier.contains("決まっていません") ? "日程はまだ未定です。" : "日程は決まっています。",
                    "sourceIDs": [], "supportingQuote": earlier,
                ])
            }
            if question.contains("mixed-local") {
                guard texts.contains("PRIVATE_BYTES_NEVER_SEND"), texts.contains("APPROVED_PUBLIC_EXCERPT") else {
                    throw Check("mixed materials did not reach the local model")
                }
            }
            return try JSONSerialization.data(withJSONObject: [
                "action": "reply", "mode": mode == "conversation" ? "conversation" : "clarify",
                "text": mode == "conversation" ? "私もそう思います。" : "どの変更でしょうか？",
                "sourceIDs": [], "supportingQuote": "",
            ])
        }
        let modes: [(String, ModelChoice, ModelChoice)] = [
            ("local-local", .local, .local), ("cloud-local", cloud, .local),
            ("local-cloud", .local, cloud), ("cloud-cloud", cloud, cloud),
        ]
        let history = (1...8).map { ConversationLine(speaker: $0 % 2 == 0 ? "自分" : "相手側",
                                                     text: "歴史行_HIST_\($0)_END") }
        for (label, reply, summary) in modes {
            let question = "example/wire#42 通知の再試行を減らした理由は何ですか？ \(label)"
            let result = try await model.reply(question: question, history: history, knowledge: snapshot,
                                               choice: reply, isCurrent: { true })
            guard result != nil, (reply == .local || result?.citations.count == 1) else {
                throw Check("matrix reply failed: \(label) \(String(describing: result))")
            }
            let transcript = [SummaryLine(id: "utterance-\(label)", time: "00:00:03", speaker: "自分",
                                          text: "模擬の文字起こし \(label)")]
            let resultSummary = try await model.summary(transcript, choice: summary)
            guard resultSummary.contains("[00:00:03]"), resultSummary.contains("該当なし") else {
                throw Check("matrix summary failed: \(label)")
            }
            print("PASS", label)
        }
        let alias = "通知係のプルリクエスト四十二番について聞きます。"
        let spoken = [
            ("通知係のプルリクエスト42番の変更は何ですか？", [ConversationLine]()),
            ("通知係のプルリクエスト四十二番の変更は何ですか？", []),
            ("四十二番にした変更の理由は何ですか？", [ConversationLine(speaker: "相手側", text: alias)]),
            ("なぜ再試行を減らしたのですか？", [ConversationLine(speaker: "相手側", text: alias)]),
        ]
        for (question, history) in spoken {
            guard case let .needsEvidence(items, identified) = try snapshot.search(question: question, history: history),
                  identified, !items.isEmpty, items.allSatisfy({ $0.document.path == publicFile.path }) else {
                throw Check("spoken PR did not narrow to the right repository: \(question)")
            }
        }
        guard case .ambiguous = try snapshot.search(question: "プルリクエスト四十二番の変更は何ですか？", history: []) else {
            throw Check("same-number PRs were not ambiguous")
        }
        let followUp = try await model.reply(
            question: "なぜ再試行を減らしたのですか？ spoken-pr", history: [.init(speaker: "相手側", text: alias)],
            knowledge: snapshot, choice: cloud, isCurrent: { true }
        )
        guard followUp?.text.contains("二重送信") == true,
              followUp?.citations.allSatisfy({ $0.hasPrefix(publicFile.path) }) == true else {
            throw Check("spoken PR reply did not use the right reason")
        }
        print("PASS spoken PR: Arabic and Japanese numerals, aliases, ambiguity and follow-up")
        for (question, path) in [("通知係の処理は何回ですか", publicFile.path),
                                 ("検証係の設定は何秒ですか", privateFile.path)] {
            guard case let .needsEvidence(items, identified) = try snapshot.search(
                question: question, history: [.init(speaker: "相手側", text: alias)]
            ), identified, !items.isEmpty, items.allSatisfy({ $0.document.path == path }) else {
                throw Check("spoken repository alias without a PR number selected the wrong document")
            }
        }
        print("PASS repository names without a PR number took priority over earlier context")
        let lastTopic = [ConversationLine(speaker: "相手側", text: "検証係の連打はどうなりましたか")]
        guard case let .needsEvidence(related, true) = try snapshot.search(
            question: "検証が変えたのは連打ですか", history: lastTopic
        ), !related.isEmpty, related.allSatisfy({ $0.document.path == privateFile.path }),
              case .needsEvidence([], false) = try snapshot.search(
                question: "何の回数ですか", history: lastTopic
              ) else { throw Check("unresolved work follow-up became an uncited conversational assertion") }
        print("PASS work follow-ups require the same topic in the source or a clarification")

        for question in ["昼休みに通知を読みましたか？", "四十二番の席ですか？", "今日の司会担当ですか？"] {
            guard case .conversational = try snapshot.search(question: question, history: []) else {
                throw Check("ordinary conversation was interpreted as an internal question: \(question)")
            }
        }
        print("PASS overlapping common words did not select knowledge")
        guard case let .needsEvidence(items, confirmed) = try snapshot.search(
            question: "赤い封筒はどこでしたか？", history: []
        ), confirmed, items.first?.document.path == glossary.path else {
            throw Check("registered two-character term was not looked up")
        }
        print("PASS registered two-character glossary term selected")
        let noisy = try await model.reply(question: "通知らしですか", history: [], knowledge: snapshot,
                                          choice: .local, isCurrent: { true })
        guard noisy == nil else { throw Check("a conversational response asserted an uncited glossary definition") }
        print("PASS uncited company terms introduced only by the generated reply were suppressed")
        for previous in [[], [.init(speaker: "相手側", text: "通知しました。")],
                         [.init(speaker: "自分", text: "通知しました？")],
                         [.init(speaker: "自分", text: "通知しませんでした。")]] as [[ConversationLine]] {
            let reply = try await model.reply(question: "通知らしたか", history: previous,
                                              knowledge: snapshot, choice: .local, isCurrent: { true })
            guard reply == nil else { throw Check("unconfirmed past action was spoken as the user's own") }
        }
        let reported = try await model.reply(question: "印刷しましたか。",
            history: [.init(speaker: "自分", text: "私は印刷しました。")], knowledge: snapshot,
            choice: .local, isCurrent: { true })
        let acknowledgement = try await model.reply(question: "説明を続けていいですか。", history: [],
            knowledge: snapshot, choice: .local, isCurrent: { true })
        guard reported?.text == "はい、印刷しました。", acknowledgement?.text == "分かりました。" else {
            throw Check("a supported action or a plain acknowledgement was lost")
        }
        let choice = try await model.reply(question: "今日は冊子と動画のどちらで説明を聞きたいですか。",
            history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard choice?.text == "動画でお願いできますか。" else { throw Check("echoed choice escaped repair") }
        print("PASS attributed past actions, acknowledgements and a single-option follow-up")
        let mismatchedClaim = try await model.reply(
            question: "赤い封筒は何の状態ですか？", history: [], knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard mismatchedClaim == nil else { throw Check("predicate from a different subject was accepted") }
        let corrected = try await model.reply(
            question: "赤い封筒は何を示しますか？", history: [], knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard corrected?.text == "赤い封筒は配送に失敗した通知です。",
              corrected?.citations.first?.hasPrefix(glossary.path) == true else {
            throw Check("valid claim from one source sentence was rejected")
        }
        print("PASS combined the subject and predicate only when supported by the same sentence")
        for (question, expected) in [
            ("青い封筒という用語はどういう意味ですか。", "青い封筒は配信前の通知です。"),
            ("配送が失敗したときは何色の封筒と呼びますか。", "赤い封筒は配送に失敗した通知です。"),
            ("配信前の通知の呼び方は何ですか。", "青い封筒は配信前の通知です。"),
            ("青い封筒と呼ぶのは通知を配信する前ですか。", "青い封筒は配信前の通知です。"),
            ("赤い封筒と青い封筒にはどんな違いがありますか。", "赤い封筒は配送に失敗した通知で、青い封筒は配信前の通知です。"),
        ] {
            let reply = try await model.reply(question: question, history: [], knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
            guard reply?.text == expected, reply?.citations.first?.hasPrefix(glossary.path) == true else {
                throw Check("supported glossary definition was suppressed: \(question)")
            }
        }
        let reversedDefinition = try await model.reply(
            question: "青い封筒と赤い封筒にはどんな違いがありますか。", history: [], knowledge: snapshot,
            choice: .local, isCurrent: { true }
        )
        guard reversedDefinition == nil else { throw Check("two unrelated subjects and predicates were combined") }
        print("PASS glossary phrasings and paired definitions keep each subject tied to its source")
        let noRecordedReason = try await model.reply(
            question: "example/wire#77 理由記載の照合をお願いします。", history: [], knowledge: snapshot,
            choice: .local, isCurrent: { true }
        )
        guard noRecordedReason?.text == "再試行回数は1回ですが、理由は確認できません。",
              noRecordedReason?.citations.first?.hasPrefix(noReason.path) == true else {
            throw Check("documented change and unconfirmed reason were not returned")
        }
        for question in ["example/wire#77 理由記載の照合をお願いします。根拠不足",
                         "example/wire#42 理由記載の照合をお願いします。"] {
            let unsupported = try await model.reply(question: question, history: [], knowledge: snapshot,
                                                    choice: .local, isCurrent: { true })
            guard unsupported == nil else { throw Check("incorrect qualification about evidence was accepted") }
        }
        print("PASS missing reason reported only with a supported change and no available explanation")

        let introduction = try await model.reply(
            question: "こんにちは、最近は問い合わせの窓口を担当しています。",
            history: [.init(speaker: "相手側", text: "山田です。最近は開発環境を準備しています。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard introduction?.text.contains("問い合わせ") == true else {
            throw Check("introduction reply did not refer to the current topic")
        }
        print("PASS outdated topic rejected and introduction regenerated")

        let repeated = try await model.reply(
            question: "次の会議は3時です。何時に集まればよいですか？",
            history: [.init(speaker: "相手側", text: "会議の日程は決まっていますか。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard repeated == nil else { throw Check("the previous question was repeated as an answer") }
        print("PASS previous question rejected as an answer")

        let unrelated = [ConversationLine(speaker: "相手側", text: "検証係が担当するプルリクエスト四十二番です。")]
        let invented = try await model.reply(
            question: "来週は誰が出張しますか？", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard invented == nil else { throw Check("invented schedule was accepted") }
        for (previous, shouldDisplay) in [
            ("どなたになるか確認します。", false), ("来週は鈴木さんが出走する予定です。", false),
            ("来週はAさんが出走する予定です。", true),
        ] {
            let reply = try await model.reply(question: "来週は誰が出走しますか？",
                history: [.init(speaker: "相手側", text: previous)], knowledge: snapshot, choice: .local,
                isCurrent: { true })
            guard (reply != nil) == shouldDisplay else { throw Check("the named participant lacked a matching statement") }
        }
        let noProfile = try await model.reply(
            question: "自己紹介してください。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard noProfile?.text.contains("確認できていません") == true else {
            throw Check("personal biography did not state uncertainty")
        }
        let profile = try await model.reply(
            question: "自己紹介してください。",
            history: [.init(speaker: "自分", text: "決済APIの品質管理を担当しています。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard profile?.text.contains("決済API") == true else { throw Check("explicit personal history was lost") }
        let schedule = try await model.reply(
            question: "明日の会議には何時に集まりますか？",
            history: [.init(speaker: "相手側", text: "明日の会議は午後三時です。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard schedule?.text.contains("3時") == true else { throw Check("explicit schedule was not accepted") }
        print("PASS no invented personal or schedule facts; explicit details accepted from the conversation")
        let pendingQuestion = "会議の日程は決まっていますか？"
        let unverified = try await model.reply(question: pendingQuestion, history: unrelated, knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
        guard unverified?.text.contains("確認できていません") == true else {
            throw Check("unverified status did not remain uncertain")
        }
        let unsupportedUndecided = try await model.reply(
            question: "提出の期限は確定していますか？", history: unrelated, knowledge: snapshot,
            choice: .local, isCurrent: { true }
        )
        guard unsupportedUndecided == nil else { throw Check("unverified deadline became undecided") }
        for (fact, expected) in [("会議の日程は決まっていません。", "未定"),
                                 ("会議の日程は確定しました。", "決まっています")] {
            let verified = try await model.reply(question: pendingQuestion,
                history: [.init(speaker: "相手側", text: fact)], knowledge: snapshot,
                choice: .local, isCurrent: { true })
            guard verified?.text.contains(expected) == true else { throw Check("confirmed schedule status was lost") }
        }
        print("PASS date/deadline status kept unverified, undecided and decided distinct")
        let checkedDeadline = try await model.reply(
            question: "締め切りは金曜日です。いつまでに用意しますか？", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard checkedDeadline?.text == "締め切りは金曜日です。" else {
            throw Check("the reported fact was not isolated from unsupported text")
        }
        let tenseChanged = try await model.reply(
            question: "次の会議は水曜日です。何曜日でしたっけ。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard tenseChanged == nil else { throw Check("the response changed the time of the conference") }
        let invitation = try await model.reply(
            question: "最初に私が画面を共有しましょうか。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard invitation?.text.contains("共有してください") == true else {
            throw Check("invitation did not get a response")
        }
        let hurried = try await model.reply(
            question: "資料を後で送ってもらえますか。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard hurried == nil else { throw Check("the response changed the requested deadline") }
        print("PASS grounded one-sentence format, tense and request timing")
        let punctuation = try await model.reply(
            question: "次の議題に移りましょうか。", history: [], knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard punctuation?.text == "次の議題に移ります。" else { throw Check("repeated punctuation remained") }
        let feasibility = "資料を今日中に読めそうですか？"
        for history in [[], [.init(speaker: "相手側", text: "資料は今日中に読めます。")],
                        [.init(speaker: "自分", text: "資料は今日中に送付します。")],
                        [.init(speaker: "自分", text: "資料を今日中に読めるか確認します。")]] as [[ConversationLine]] {
            let unconfirmed = try await model.reply(question: feasibility, history: history, knowledge: snapshot,
                                                    choice: .local, isCurrent: { true })
            guard unconfirmed?.text == "今日中に読めるか確認します。" else {
                throw Check("an unconfirmed commitment was accepted")
            }
        }
        let confirmedCapability = try await model.reply(question: feasibility,
            history: [.init(speaker: "自分", text: "資料は今日中に読めます。")],
            knowledge: snapshot, choice: .local, isCurrent: { true })
        guard confirmedCapability?.text == "資料は今日中に読めます。" else { throw Check("explicit availability was lost") }
        let opposite = try await model.reply(question: feasibility,
            history: [.init(speaker: "自分", text: "資料は今日中に読めません。")],
            knowledge: snapshot, choice: .local, isCurrent: { true })
        guard opposite == nil else { throw Check("negative availability was reversed") }
        print("PASS punctuation collapsed; deadline capability requires an explicit matching statement by the user")

        let mixed = try await model.reply(question: "通知の再試行を減らした理由は何ですか？ mixed-local",
                                          history: [], knowledge: snapshot, choice: cloud, isCurrent: { true })
        guard mixed != nil else { throw Check("mixed documents did not use local route") }
        print("PASS mixed permissions use local")

        let gate = Gate()
        var revoked = inputs
        revoked[0].allowCloud = false
        let updatedConfig = try JSONEncoder().encode(revoked)
        let revokedResult = try await model.reply(
            question: "example/wire#42 理由は何ですか？ permission-revoked", history: [],
            knowledge: snapshot, choice: cloud,
            isCurrent: { await gate.before { try updatedConfig.write(to: config, options: .atomic) } }
        )
        guard revokedResult != nil else { throw Check("revocation did not fall back locally") }
        print("PASS cloud permission revoked after search")
        try JSONEncoder().encode(inputs).write(to: config, options: .atomic)

        let replaced = Gate()
        let original = try Data(contentsOf: publicFile)
        let replacement = Data("# 変更後\n外部送信では検証用の別の値を使います。\n".utf8)
        let modified = try await model.reply(
            question: "example/wire#42 理由は何ですか？ version-replaced", history: [],
            knowledge: snapshot, choice: cloud,
            isCurrent: { await replaced.before { try replacement.write(to: publicFile, options: .atomic) } }
        )
        guard modified?.citations.isEmpty == true else { throw Check("modified version produced a source") }
        print("PASS document replaced after search")
        do {
            _ = try await knowledge.snapshot()
            throw Check("outdated snapshot accepted")
        } catch is KnowledgeError {
            print("PASS outdated index is disabled at start")
        }
        try original.write(to: publicFile, options: .atomic)

        let deleted = try await model.reply(question: "example/pending#99 変更内容は何ですか？ during-delete",
                                             history: [], knowledge: snapshot, choice: cloud, isCurrent: { true })
        guard deleted?.citations.isEmpty == true,
              !FileManager.default.fileExists(atPath: changedFile.path) else {
            throw Check("reply after deletion retained the former source")
        }
        print("PASS delete during generation")

        let invalid = try await model.reply(question: "example/wire#42 理由は何ですか？ false-source",
                                            history: [], knowledge: snapshot, choice: cloud, isCurrent: { true })
        guard invalid == nil else { throw Check("invalid source ID accepted") }
        print("PASS invented source rejected")
        let unsupported = try await model.reply(question: "example/wire#77 理由は何ですか？ reason-not-in-source",
                                                history: [], knowledge: snapshot, choice: cloud, isCurrent: { true })
        guard unsupported == nil else { throw Check("reason without evidence accepted") }
        print("PASS unsupported reason rejected")

        let stale = Gate()
        do {
            _ = try await model.reply(
                question: "example/wire#42 理由は何ですか？ stale-before-send", history: [],
                knowledge: snapshot, choice: cloud, isCurrent: { await stale.before { throw Check("revised") } }
            )
            throw Check("stale recognition sent")
        } catch is CancellationError {
            print("PASS stale recognition suppressed before network")
        }

        do {
            _ = try await model.summary([.init(id: "genuine", time: "00:00:01", speaker: "自分",
                                              text: "偽の発言IDを検査 fraud-id-summary")],
                                        choice: .openAI("fixture-bad-summary"))
            throw Check("fake summary source accepted")
        } catch MeetingModelError.invalidResult {
            print("PASS invented summary source rejected")
        }
        let longNotes = (1...24).map { index in
            SummaryLine(id: "long-meeting-id:zoom:1:\(index):\(index + 1)", time: "00:00:01",
                        speaker: "自分", text: "長い要約の試験\(index) " + String(repeating: "議事", count: 75))
        }
        let compact = try await model.summary(longNotes, choice: .local)
        guard await consolidation.next() > 3, compact.contains("長い要約の試験 [00:00:01]"),
              !compact.contains("long-meeting-id") else {
            throw Check("large batch summaries were not compacted and mapped back to timestamps")
        }
        print("PASS oversized batch notes compacted and merged with original timestamps")
        let checkedSummary = try await model.summary([
            .init(id: "one", time: "00:00:01", speaker: "相手側",
                  text: "要約の決定欄の検査。通知の再試行を一回にすることで合意しました。"),
            .init(id: "two", time: "00:00:02", speaker: "相手側", text: "赤い封筒は配信する前の通知ですか。"),
            .init(id: "three", time: "00:00:03", speaker: "自分", text: "田中が木曜日までに設定値を更新します。"),
        ], choice: .local)
        guard checkedSummary.contains("合意しました。 [00:00:01]"),
              checkedSummary.contains("木曜日までに設定値を更新します。 [00:00:03]"),
              ["配信する前", "提案に賛成", "佐藤", "来週"].allSatisfy({ !checkedSummary.contains($0) }) else {
            throw Check("the summary did not keep only grounded decisions and actions")
        }
        print("PASS questions, prompt and invented assignments excluded from the final summary")
    }

    static func runReal(_ root: URL, commit: String, choice: ModelChoice) async throws {
        let publicFile = root.appendingPathComponent("wire-public.md")
        let privateFile = root.appendingPathComponent("wire-private.md")
        try """
        # 通知の再試行
        https://github.com/example/notify/pull/42
        再試行を一回にしたのは二重送信を防ぐためです。
        """.write(to: publicFile, atomically: true, encoding: .utf8)
        try """
        # 別チームの通知
        https://github.com/example/mailer/pull/42
        private-secret-marker
        一回に減らしたのは連打を防ぐためです。
        """.write(to: privateFile, atomically: true, encoding: .utf8)
        let knowledge = KnowledgeIndex(inputs: [
            .init(kind: .text, path: publicFile.path, allowCloud: true),
            .init(kind: .text, path: privateFile.path),
            .init(kind: .git, path: root.appendingPathComponent("git").path),
        ], cacheDirectory: root.appendingPathComponent("cache"))
        try await knowledge.refresh()
        let snapshot = try await knowledge.snapshot()
        let history = [ConversationLine(speaker: "自分", text: "example/notify のPR 42の件です。")]
        let model = ModelEngine()
        if let reason = model.availability(for: choice) {
            throw Check(reason)
        }
        print("MODEL", choice)
        model.prewarm(choice)
        let cases: [(String, [ConversationLine])] = [
            ("通知の再試行を一回にした理由は何ですか？", history),
            ("PR 42の再試行を一回にした理由は何ですか？", []),
            ("山田です。最近は、新しく入った方の開発環境を整えています。", []),
            ("山田です。最近は問い合わせの窓口を担当しています。", [
                .init(speaker: "相手側", text: "山田です。最近は、新しく入った方の開発環境を整えています。"),
            ]),
            ("それでですね", []),
            ("調べたコミット " + commit + " の資料から、最大値はいくつに変更されましたか？", []),
        ]
        for (question, history) in cases {
            let start = ContinuousClock.now
            do {
                print("QUESTION", question)
                let candidate = try await model.reply(question: question, history: history, knowledge: snapshot,
                                                      choice: choice, isCurrent: { true })
                print("ANSWER", start.duration(to: .now), candidate?.text ?? "(wait)", candidate?.citations ?? [])
            } catch {
                print("MODEL_ERROR", error.localizedDescription)
            }
        }
        do {
            let summary = try await model.summary([
                .init(id: "a", time: "00:00:01", speaker: "相手側", text: "通知を二重送信しないために再試行を一回に減らしましょう。"),
                .init(id: "b", time: "00:00:04", speaker: "自分", text: "賛成です。木曜日までに田中が設定値を更新します。"),
            ], choice: choice)
            print("SUMMARY", summary)
        } catch {
            print("SUMMARY_ERROR", error.localizedDescription)
        }
    }
}

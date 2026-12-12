// Verify reply grounding, model selection, and external request boundaries.

import Foundation

private struct Check: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    // Preserve a model check failure for the test report.
    init(_ message: String) { self.message = message }
}

private actor Gate {
    private var checks = 0

    // Run a fixture change on the second check.
    func before(_ mutation: @Sendable () throws -> Void) -> Bool {
        checks += 1
        if checks == 2 {
            return (try? mutation()) != nil
        }
        return true
    }

    // Advance the simulated call counter.
    func next() -> Int {
        checks += 1
        return checks
    }
}

@main struct ModelChecks {
    // Exercise model responses against controlled reference material.
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        if CommandLine.arguments[2] == "real" {
            let commit = CommandLine.arguments[3]
            let choice = CommandLine.arguments.dropFirst(4).first.map(ModelChoice.openAI) ?? .local
            try await runReal(root, commit: commit, choice: choice)
            return
        }
        try await runMock(root, port: CommandLine.arguments[2])
    }

    // Check model behavior with recorded requests and controlled responses.
    static func runMock(_ root: URL, port: String) async throws {
        let endpoint = URL(string: "http://127.0.0.1:\(port)/v1/responses")!
        let cloud = ModelChoice.openAI("fixture-model")
        let publicFile = root.appendingPathComponent("wire-approved-new.md")
        let privateFile = root.appendingPathComponent("wire-private-never-send.md")
        let changedFile = root.appendingPathComponent("wire-delete-pending.md")
        let noReason = root.appendingPathComponent("wire-no-reason.md")
        let glossary = root.appendingPathComponent("glossary.md")
        let labeling = root.appendingPathComponent("wire-private-labels.md")
        let otherLabeling = root.appendingPathComponent("wire-private-other-labels.md")
        let passed = "銀の入荷ラベルは点検に合格した箱です。"
        let failed = "銅の入荷ラベルは点検に合格しなかった箱です。"
        let repacked = "鉄の入荷ラベルは梱包し直した箱です。"
        let collided = "藍の入荷ラベルは台車に衝突した箱です。"
        let crossed = "点検に合格したときは何の入荷ラベルと呼びますか。"
        let names: [(question: String, reply: String, quote: String, allowed: Bool)] = [
            ("銀の入荷ラベルという用語はどういう意味ですか。", passed, passed, true),
            ("点検に合格したときはどの入荷ラベルと呼びますか。",
             "点検に合格したときは銀の入荷ラベルと呼びます。", passed, true),
            ("点検に合格した時はどの入荷ラベルと呼びますか。",
             "点検に合格したときは銀の入荷ラベルと呼びますか。", passed, false),
            ("点検に合格しなかったときはどの入荷ラベルと呼びますか。",
             "点検に合格しなかったときは銅の入荷ラベルと呼びます。", failed, true),
            ("点検に合格した場合はどの入荷ラベルと呼びますか。",
             "点検に合格したときは銅の入荷ラベルと呼びます。", passed, false),
            ("梱包し直したときはどの入荷ラベルと呼びますか。",
             "梱包し直したときは銀の入荷ラベルと呼びます。", passed, false),
            ("点検に合格しなかった場合はどの入荷ラベルと呼びますか。",
             "点検に合格しなかったときは銀の入荷ラベルと呼びます。", passed, false),
            ("台車が衝突したときはどの入荷ラベルと呼びますか。",
             "台車が衝突したときは藍の入荷ラベルと呼びます。", collided, false),
            (crossed, "点検に合格したときは鉄の入荷ラベルと呼びます。", passed, false),
        ]
        let config = root.appendingPathComponent("wire-knowledge.json")
        let inputs = [
            KnowledgeInput(kind: .text, path: publicFile.path, allowCloud: true),
            .init(kind: .text, path: privateFile.path),
            .init(kind: .text, path: changedFile.path, allowCloud: true),
            .init(kind: .text, path: noReason.path, allowCloud: true),
            .init(kind: .text, path: glossary.path),
            .init(kind: .text, path: labeling.path),
            .init(kind: .text, path: otherLabeling.path),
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
        # 整理札
        白の整理札は未着を表します。黒の整理札は到着を表します。
        """.write(to: glossary, atomically: true, encoding: .utf8)
        try "# 入荷ラベル\n\(passed)\(failed)".write(to: labeling, atomically: true, encoding: .utf8)
        try "# 入荷ラベル\n\(repacked)\(collided)".write(to: otherLabeling, atomically: true, encoding: .utf8)
        try JSONEncoder().encode(inputs).write(to: config, options: .atomic)
        let knowledge = KnowledgeIndex(inputs: inputs, cacheDirectory: root.appendingPathComponent("wire-cache")) {
            try JSONDecoder().decode([KnowledgeInput].self, from: Data(contentsOf: config))
        }
        try await knowledge.refresh()
        let snapshot = try await knowledge.snapshot()
        let intro = Gate()
        let plainIntro = Gate()
        let firstIntroduction = Gate()
        let consultation = Gate()
        let consolidation = Gate()
        let correctedClaim = Gate()
        let choiceAttempt = Gate()
        let offerAttempt = Gate()
        let preferenceAttempt = Gate()
        let tentativeAttempt = Gate()
        let timingAttempt = Gate()
        let arrivalAttempt = Gate()
        let reasonEchoAttempt = Gate()
        let requestAttempt = Gate()
        let overviewAttempt = Gate()
        let forwardRequestAttempt = Gate()
        let experienceAttempt = Gate()
        let unsolicitedAttempt = Gate()
        let offer = "画面を共有しましょうか。"
        let offerPreferences = [
            ("画面の文字は読めないので口で説明してください。", "画面は読めないので、口頭で説明してください。"),
            ("確認したいので画面を見せてください。", "画面の共有をお願いします。"),
        ]
        let nonquestions: [(current: String, previous: String, reply: String)] = [
            ("地図を先に見せるほうが分かりやすいと思います。", "発表の冒頭は何からにしますか。",
             "地図を先に見せると、聞き手が順路をイメージしやすそうですね。"),
            ("仕上げの色を決められずに迷っています。", "展示の支度はどこで困っていますか。",
             "会場の照明で色を見比べてみませんか。"),
            ("下書きは半分までできました。", "冊子の進み具合はいかがですか。",
             "残りのページで手伝えるところはありますか。"),
            ("いえ、木曜日です。", "下見は金曜日でしたか。", "下見は木曜日ですね。"),
            ("いえ、木曜日です。", "展示は金曜日からでしたか。", "展示は木曜日からですね。"),
        ]
        let plainUncertainty: [(question: String, draft: String, expected: String?)] = [
            ("会議のメモはどこにありますか？", "メモの場所が分からない。", "メモの場所が分かりません。"),
            ("会議の議事メモはどこにありますか？", "私は議事メモの場所がわからない", "私は議事メモの場所がわかりません。"),
            ("今日中に対応できますか？", "今日の期限に対応できるかは確認できていない。", "今日の期限に対応できるかは確認できていません。"),
            ("明日までに返答できますか？", "まだ明日までに返答できるか確認できていない。", "まだ明日までに返答できるか確認できていません。"),
            ("今日中に手配できますか？", "今日中に手配します。", nil),
            ("今日中に共有できますか？", "今日中には共有できません。", nil),
            ("今日中に転送できますか？", "今日中に転送できますしメモの場所が分からない。", nil),
            ("今日中に提出できますか？", "今日中に提出できないので場所が分からない。", nil),
        ]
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
            if let wording = plainUncertainty.first(where: { $0.question == question }) {
                guard mode == "fact_unknown", texts.isEmpty else {
                    throw Check("unverified fact was routed to a different response mode")
                }
                return try JSONSerialization.data(withJSONObject: ["mode": "unknown", "text": wording.draft])
            }
            // Encode a fixture reply that uses the conversation alone.
            func conversation(_ text: String) throws -> Data {
                try JSONSerialization.data(withJSONObject: ["text": text])
            }
            // Encode a fixture reply with its selected source and quote.
            func grounded(_ text: String, quote: String, mode: String = "grounded") throws -> Data {
                let sources = request["sources"] as! [[String: String]]
                guard let source = sources.first(where: { $0["excerpt"]?.contains(quote) == true }),
                      let id = source["id"] else { throw Check("expected document was not passed to generation") }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": mode, "text": text, "sourceIDs": [id], "supportingQuote": quote,
                ])
            }
            if let example = names.first(where: { $0.question == question }) {
                if question == crossed {
                    let sources = request["sources"] as! [[String: String]]
                    let ids = sources.filter {
                        $0["excerpt"]?.contains(passed) == true || $0["excerpt"]?.contains(repacked) == true
                    }.compactMap { $0["id"] }
                    guard ids.count == 2 else { throw Check("two distinct label sources were not retrieved") }
                    return try JSONSerialization.data(withJSONObject: [
                        "action": "reply", "mode": "grounded", "text": example.reply,
                        "sourceIDs": ids, "supportingQuote": example.quote,
                    ])
                }
                return try grounded(example.reply, quote: example.quote)
            }
            if question == "example/wire#42 ではなぜ通知の再試行を減らしたのですか。" {
                if await reasonEchoAttempt.next() == 1 {
                    return try JSONSerialization.data(withJSONObject: [
                        "action": "reply", "mode": "clarify", "text": "通知の再試行を減らした理由は何でしょうか。",
                        "sourceIDs": [], "supportingQuote": "",
                    ])
                }
                let quote = "通知の再試行を一回にしたのは通知の二重送信を防ぐためです。"
                return try grounded(quote, quote: quote)
            }
            if question.contains("整理札の違い") {
                let first = "白の整理札は未着を表します。"
                return try grounded("白の整理札と黒の整理札には違いがあります。" + first + "黒の整理札は到着を表します。", quote: first)
            }
            if question == "打合せの日程は月曜日と水曜日のどちらに決まりましたか。" {
                return try JSONSerialization.data(withJSONObject: ["mode": "unknown", "text": "打合せの日程は確認できない。"])
            }
            if question.contains("どんな違い") || question.contains("封筒の違い") {
                let red = "赤い封筒は配送に失敗した通知です。"
                let text: String
                if question.contains("青い封筒と赤い封筒"), question.hasSuffix("？") {
                    text = "赤い封筒は配信前の通知です。青い封筒は配送に失敗した通知です。"
                } else if question.contains("青い封筒と赤い封筒") {
                    text = "赤い封筒は配信前の通知で、青い封筒は配送に失敗した通知です。"
                } else if question.hasSuffix("？") || question.contains("封筒の違い") {
                    text = red + "青い封筒は配信前の通知です。"
                } else {
                    text = "赤い封筒は配送に失敗した通知で、青い封筒は配信前の通知です。"
                }
                return try grounded(text, quote: red)
            }
            if question.contains("PRの説明を読み上げて") {
                let quote = "通知の再試行を一回にしたのは通知の二重送信を防ぐためです。"
                if question.contains("重複") { return try grounded("二重送信を防ぐため、" + quote, quote: quote) }
                let number = question.contains("別番号") ? "43" : "42"
                return try grounded("通知係のプルリクエスト " + number + "番では、" + quote, quote: quote)
            }
            if question.contains("という用語は") || question.contains("の呼び方は") || question.contains("と呼ぶのは") {
                let blue = "青い封筒は配信前の通知です。"
                if question.contains("の呼び方は") {
                    let sources = request["sources"] as! [[String: String]]
                    guard sources.count > 1 else { throw Check("the glossary question needs a distractor source") }
                    return try JSONSerialization.data(withJSONObject: [
                        "action": "reply", "mode": "grounded", "text": blue,
                        "sourceIDs": sources.compactMap { $0["id"] }, "supportingQuote": blue,
                    ])
                }
                return try grounded(blue, quote: blue)
            }
            if question.contains("何色の封筒と") {
                let red = "赤い封筒は配送に失敗した通知です。"
                return try grounded("配送が失敗したときは赤い封筒と呼びます。", quote: red)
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
            if question.hasPrefix("example/wire#77 再試行回数") {
                let text = question.contains("何回") ? "再試行回数は1回です。" : "再試行回数は1回ではありません。"
                return try JSONSerialization.data(withJSONObject: ["mode": "grounded", "text": text])
            }
            if question == "通知らしたか" { return try conversation("はい、通知しました。") }
            if question == "申込書を送ってもらえますか。" { return try conversation("申込書を送る準備はできています。") }
            if question == "少し考えています。" { return try conversation("") }
            if question == "次の打合せは4時です。何時に集まればいいですか。" {
                let fact = "次の打合せは4時です。"
                let answer = await arrivalAttempt.next() == 1 ? fact : "4時に集まりましょう。"
                return try JSONSerialization.data(withJSONObject: ["mode": "conversation", "text": answer, "supportingQuote": fact])
            }
            if question == "私が映像を映しましょうか。" { return try conversation("映像を始めましょうか。") }
            if question == "どんな仕事をしていますか。" {
                return try JSONSerialization.data(withJSONObject: ["mode": "unknown", "text": "現在のモードが不明です。"])
            }
            if question == "はじめに自己紹介をしてもいいですか。" {
                return try conversation(await offerAttempt.next() == 1 ?
                    "自己紹介をしましょうか。" : "どうぞ、お願いします。")
            }
            if question == "最初に私が資料を説明しましょうか。" {
                return try conversation(await offerAttempt.next() == 3 ?
                    "私が資料を説明します。" : "ぜひ聞かせてください。")
            }
            if question == "先にこちらで議事録を共有しましょうか。" {
                return try conversation("承知いたしました。議事録の共有をお願いします。")
            }
            if question == "こちらで資料の画面を共有しましょうか。" {
                return try conversation("手元で資料を変更しました。画面共有をお願いします。")
            }
            if question == offer {
                let history = request["history"] as! [[String: String]]
                guard history.count == 1, let line = history.first, line["speaker"] == "自分",
                      let preference = offerPreferences.first(where: { $0.0 == line["text"] }) else {
                    throw Check("the offer lost the user's stated preference")
                }
                return try conversation(preference.1)
            }
            if question == "参考資料を後ほど送っていただけますか。" {
                return try conversation(await requestAttempt.next() == 1 ?
                    "参考資料を後ほど送っていただけませんか。" : "参考資料は後ほどお送りします。")
            }
            if question == "資料を後で送ってもらえますか。" {
                return try conversation(await forwardRequestAttempt.next() == 1 ?
                    "資料を送付しますか？" : "資料は後ほどお送りします。")
            }
            if question == "追加資料を後で送ってもらえますか。" {
                return try conversation("どの資料を送りますか？")
            }
            if question == "添付ファイルを確認してもらえますか。" {
                return try conversation("どのファイルか教えていただけますか。")
            }
            if question.contains("午前と午後のどちらに説明を聞きたい") {
                guard mode == "conversation", (request["history"] as! [Any]).isEmpty else {
                    throw Check("the other party's preference remained in the local answer prompt")
                }
                return try conversation(await tentativeAttempt.next() == 1 ?
                    "午前に説明を聞きたいです。" : "午前でお願いできますか。")
            }
            if question.contains("写真と地図") || question.contains("地図か写真") {
                let earlier = request["history"] as! [[String: String]]
                guard mode == "conversation", earlier.count == 1, earlier[0]["speaker"] == "自分",
                      earlier[0]["text"] == "先に地図を見たいです。" else {
                    throw Check("the model received the wrong speaker's preference")
                }
                return try conversation(await preferenceAttempt.next() == 1 ?
                    "写真を見たいです。" : "先に地図を見たいです。")
            }
            if question == "次の会議の日程は午前と午後のどちらに決まりましたか。" {
                guard mode == "fact_unknown" else { throw Check("a factual choice was treated as a preference") }
                return try JSONSerialization.data(withJSONObject: ["mode": "unknown", "text": "次の会議は午後です。"])
            }
            if question == "example/wire#77 の変更理由は何ですか。" {
                guard mode == "identified", (request["sources"] as! [Any]).count == 1 else {
                    throw Check("the reply without a reason did not have a single source")
                }
                return try JSONSerialization.data(withJSONObject: [
                    "mode": "unknown", "text": "再試行回数は1回ですが、理由はこの資料では確認できません。",
                    "supportingQuote": "再試行回数は1回です。",
                ])
            }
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
                let earlier = request["history"] as! [[String: String]]
                guard mode == "conversation", earlier.map({ $0["speaker"] }) == ["相手側", "自分"],
                      earlier.last?["text"] == "今の担当について教えていただけますか。" else {
                    throw Check("the previous question and both speakers did not reach the model")
                }
                let text = await intro.next() == 1 ?
                    "開発環境の準備について教えてください。" :
                    "問い合わせの窓口なら、いろいろな部署の方とお話しする機会がありそうですね。"
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "text": text,
                    "sourceIDs": [], "supportingQuote": "",
                ])
            }
            if question == "大森です。受付の改善を担当しています。" {
                return try conversation(await plainIntro.next() == 1 ?
                    "私は受付の改善を担当しています。" : "受付の改善は初めて訪れる人にも大切な取り組みですね。")
            }
            if question == "佐藤です。今週は電話相談を担当しています。" {
                guard (request["history"] as! [[String: String]]).isEmpty else {
                    throw Check("an unrelated earlier question reached an independent introduction")
                }
                return try conversation(await firstIntroduction.next() == 1 ?
                    "電話相談に具体的な感想を持っています。" : "電話相談ではどんな相談が多いですか？")
            }
            if question == "説明会の参加者を増やしたいです。どんな案がよさそうですか。" {
                return try conversation(await consultation.next() == 1 ?
                    "参加者を増やすための案をいくつかご提案できますか。" : "説明会の要点を紹介する短い動画を公開してみませんか。")
            }
            if question == "冊子の修正はほぼ終わっています。" {
                return try conversation("こちらで冊子を週末までに印刷します。")
            }
            if question == "最近はプルリクエスト42番の変更理由が気になっています。" {
                guard mode == "identified", texts.contains("通知の二重送信") else {
                    throw Check("a source-backed technical concern was treated as an introduction")
                }
                let quote = "通知の再試行を一回にしたのは通知の二重送信を防ぐためです。"
                return try grounded(quote, quote: quote)
            }
            if question == "通知係のプルリクエスト 42番について教えてください。" {
                guard mode == "identified", texts.contains("通知の二重送信") else {
                    throw Check("the model did not receive the identified PR")
                }
                if await overviewAttempt.next() == 1 {
                    return try JSONSerialization.data(withJSONObject: [
                        "mode": "clarify", "text": "どのような内容を指していますか。", "sourceIDs": [], "supportingQuote": "",
                    ])
                }
                let quote = "通知の再試行を一回にしたのは通知の二重送信を防ぐためです。"
                return try grounded(quote, quote: quote)
            }
            if question == "通知係のプルリクエスト 42番の担当者について教えてください。" {
                return try JSONSerialization.data(withJSONObject: [
                    "mode": "clarify", "text": "担当者が載っている資料はありますか。", "sourceIDs": [], "supportingQuote": "",
                ])
            }
            if nonquestions.contains(where: { $0.current == question }) {
                let lines = request["history"] as! [[String: String]]
                guard mode == "conversation", (request["sources"] as! [Any]).isEmpty,
                      lines.map({ $0["speaker"] }) == ["相手側", "自分"],
                      let lastQuestion = lines.last?["text"],
                      let example = nonquestions.first(where: { $0.current == question && $0.previous == lastQuestion })
                else { throw Check("a statement or correction lost its conversational context") }
                if question == nonquestions[0].current, await experienceAttempt.next() == 1 {
                    return try conversation("私も以前、会場の案内を担当した経験があります。")
                }
                if question == nonquestions[2].current, await unsolicitedAttempt.next() == 1 {
                    return try conversation("私が残りのページを今週中に用意します。")
                }
                return try conversation(example.reply)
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
            if question.contains("締め切りは金曜日です") || question.contains("次の会議は水曜日です") ||
                question.contains("昼休みは正午からです") {
                guard mode == "conversation_fact" else { throw Check("the current question's declared fact was lost") }
                let fact: String
                let answer: String
                if question.contains("締め切りは金曜日です") {
                    fact = "締め切りは金曜日です。"
                    if question.contains("原本を") {
                        answer = "金曜日までに原本を用意できます。"
                    } else if question.contains("書類を") {
                        answer = "金曜日の夕方までに書類を用意します。"
                    } else if question.hasSuffix("。") {
                        answer = "金曜日までに用意しますか。"
                    } else {
                        answer = await timingAttempt.next() == 1 ? fact : "金曜日までに用意します。"
                    }
                } else if question.contains("昼休みは正午からです") {
                    fact = "昼休みは正午からです。"
                    answer = question.hasSuffix("？") ? "正午から休みませんか。" : "正午から休みましょうか。"
                } else {
                    fact = "次の会議は水曜日です。"
                    answer = "今回の会議は水曜日でした。"
                }
                return try JSONSerialization.data(withJSONObject: [
                    "action": "reply", "mode": "conversation", "sourceIDs": [], "supportingQuote": fact,
                    "text": answer,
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
        let historyWithName = [ConversationLine(speaker: "相手側", text: alias)]
        guard case let .needsEvidence(measure, true) = try snapshot.search(
            question: "通知で1回と決めたのは何の回数ですか。", history: historyWithName),
              measure.count == 1, measure[0].document.path == publicFile.path else {
            throw Check("spoken quantity and earlier repository name did not identify the same document")
        }
        let leadQuestion = "example/wire#42 PRの説明を読み上げてください。"
        let leadReply = try await model.reply(question: leadQuestion, history: [], knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
        let wrongLead = try await model.reply(question: leadQuestion + "別番号", history: [], knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
        let repeatedReason = try await model.reply(question: leadQuestion + "重複", history: [], knowledge: snapshot,
                                                   choice: .local, isCurrent: { true })
        guard leadReply?.text == "通知の再試行を一回にしたのは通知の二重送信を防ぐためです。",
              leadReply?.citations.first?.hasPrefix(publicFile.path) == true, wrongLead == nil,
              repeatedReason?.text == leadReply?.text else {
            throw Check("spoken repository and PR number were not checked against the cited heading")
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
            ("配送が失敗したときは何色の封筒と呼びますか。", "配送が失敗したときは赤い封筒と呼びます。"),
            ("配信前の通知の呼び方は何ですか。", "青い封筒は配信前の通知です。"),
            ("青い封筒と呼ぶのは通知を配信する前ですか。", "青い封筒は配信前の通知です。"),
            ("赤い封筒と青い封筒にはどんな違いがありますか。", "赤い封筒は配送に失敗した通知で、青い封筒は配信前の通知です。"),
            ("赤い封筒と青い封筒にはどんな違いがありますか？", "赤い封筒は配送に失敗した通知で、青い封筒は配信前の通知です。"),
            ("赤い封筒と青い封筒の違いを教えてください。", "赤い封筒は配送に失敗した通知で、青い封筒は配信前の通知です。"),
            ("白の整理札と黒の整理札の違いを教えてください。", "白の整理札は未着を表し、黒の整理札は到着を表します。"),
        ] {
            let reply = try await model.reply(question: question, history: [], knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
            guard reply?.text == expected, reply?.citations.count == 1, reply?.citations.first?.hasPrefix(glossary.path) == true else {
                throw Check("supported glossary definition was suppressed: \(question)")
            }
        }
        let reversedDefinition = try await model.reply(
            question: "青い封筒と赤い封筒にはどんな違いがありますか。", history: [], knowledge: snapshot,
            choice: .local, isCurrent: { true }
        )
        guard reversedDefinition == nil else { throw Check("two unrelated subjects and predicates were combined") }
        let reversedSentences = try await model.reply(
            question: "青い封筒と赤い封筒にはどんな違いがありますか？", history: [], knowledge: snapshot,
            choice: .local, isCurrent: { true }
        )
        guard reversedSentences == nil else { throw Check("reversed definitions were joined into a spoken answer") }
        let unknownDate = try await model.reply(question: "打合せの日程は月曜日と水曜日のどちらに決まりましたか。",
                                                history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard unknownDate?.text == "打合せの日程は確認できません。" else {
            throw Check("an unverified date was not phrased as a spoken answer")
        }
        let sole = try await model.reply(question: "example/wire#77 再試行回数は何回ですか。",
                                         history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        let denied = try await model.reply(question: "example/wire#77 再試行回数は1回ですか。",
                                           history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard sole?.text == "再試行回数は1回です。", sole?.citations.first?.hasPrefix(noReason.path) == true,
              denied == nil else { throw Check("sole sentence citation accepted a contradictory answer") }
        print("PASS glossary phrasings and paired definitions keep each subject tied to its source")
        for example in names {
            let reply = try await model.reply(question: example.question, history: [], knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
            if example.allowed {
                guard reply?.text == example.reply, reply?.citations.count == 1,
                      reply?.citations.first?.hasPrefix(labeling.path) == true else {
                    throw Check("supported label definition was suppressed: \(example.question)")
                }
            } else {
                guard reply == nil else { throw Check("unsupported label definition was accepted: \(example.question)") }
            }
        }
        print("PASS label lookups preserve the name, action, actor, negation and source sentence in both directions")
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

        let reason = try await model.reply(question: "example/wire#42 ではなぜ通知の再試行を減らしたのですか。",
                                           history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard reason?.text.contains("二重送信を防ぐため") == true, reason?.citations.count == 1 else {
            throw Check("a paraphrase of the reason question replaced the supported answer")
        }

        let introduction = try await model.reply(
            question: "こんにちは、最近は問い合わせの窓口を担当しています。",
            history: [.init(speaker: "相手側", text: "山田です。最近は開発環境を準備しています。"),
                      .init(speaker: "自分", text: "今の担当について教えていただけますか。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard introduction?.text.contains("問い合わせ") == true else {
            throw Check("introduction reply did not refer to the current topic")
        }
        let namedIntroduction = try await model.reply(question: "大森です。受付の改善を担当しています。",
            history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard namedIntroduction?.text == "受付の改善は初めて訪れる人にも大切な取り組みですね。" else {
            throw Check("the reply borrowed the other speaker's role or did not accept a relevant observation")
        }
        let independentIntroduction = try await model.reply(
            question: "佐藤です。今週は電話相談を担当しています。",
            history: [.init(speaker: "相手側", text: "最近は展示を準備しています。"),
                      .init(speaker: "自分", text: "会議は何時までですか。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard independentIntroduction?.text == "電話相談ではどんな相談が多いですか？" else {
            throw Check("an independent introduction did not get a spoken question on its new topic")
        }
        print("PASS introductions preserve both speakers and earlier questions, reject old topics, and preserve ownership of a role")

        let suggested = try await model.reply(question: "説明会の参加者を増やしたいです。どんな案がよさそうですか。",
                                              history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard suggested?.text == "説明会の要点を紹介する短い動画を公開してみませんか。" else {
            throw Check("the model returned the request for ideas instead of offering one")
        }
        print("PASS a consultation offers an idea instead of asking the other speaker for the same advice")

        for move in nonquestions {
            let contextualReply = try await model.reply(
                question: move.current, history: [.init(speaker: "相手側", text: "展示の準備を始めました。"),
                                                  .init(speaker: "自分", text: move.previous)],
                knowledge: snapshot, choice: .local, isCurrent: { true }
            )
            guard contextualReply?.text == move.reply, contextualReply?.citations.isEmpty == true else {
                throw Check("a contextual reply was not carried through for a statement or correction")
            }
        }
        let declaredCommitment = "こちらで冊子を週末までに印刷します。"
        for speaker in ["相手側", "自分"] {
            let action = try await model.reply(question: "冊子の修正はほぼ終わっています。",
                history: [.init(speaker: speaker, text: declaredCommitment)], knowledge: snapshot, choice: .local,
                isCurrent: { true })
            guard speaker == "自分" ? action?.text == declaredCommitment : action == nil else {
                throw Check("the model accepted a promise without support from the user or rejected a real promise")
            }
        }
        let technicalConcern = try await model.reply(
            question: "最近はプルリクエスト42番の変更理由が気になっています。",
            history: [.init(speaker: "自分", text: "通知係のリポジトリは example/wire です。")],
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard technicalConcern?.text.contains("二重送信") == true,
              technicalConcern?.citations.first?.hasPrefix(publicFile.path) == true else {
            throw Check("the technical concern did not use the referenced material")
        }
        print("PASS nonquestions keep their context and an explicit technical concern still requires a source")

        let overview = try await model.reply(question: "通知係のプルリクエスト 42番について教えてください。",
            history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        let details = try await model.reply(question: "通知係のプルリクエスト 42番の担当者について教えてください。",
            history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard overview?.text.contains("二重送信") == true, overview?.citations.first?.hasPrefix(publicFile.path) == true,
              details?.text == "担当者が載っている資料はありますか。" else {
            throw Check("a known PR overview was returned as a question or a missing detail could not be clarified")
        }
        print("PASS an identified PR is summarized directly, while an unconfirmed detail remains open")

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
        for wording in plainUncertainty {
            let reply = try await model.reply(question: wording.question, history: [], knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
            guard reply?.text == wording.expected else {
                throw Check("unverified answer changed meaning or accepted an assertion: \(wording.draft)")
            }
        }
        print("PASS unconfirmed facts retain their meaning when phrased politely")
        let checkedDeadline = try await model.reply(
            question: "締め切りは金曜日です。いつまでに用意しますか？", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard checkedDeadline?.text == "金曜日までに用意します。" else {
            throw Check("the reply repeated the deadline instead of proposing the requested action")
        }
        let arrival = try await model.reply(question: "次の打合せは4時です。何時に集まればいいですか。",
                                            history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard arrival?.text == "4時に集まりましょう。" else { throw Check("meeting start was repeated without proposing an arrival time") }
        let rest = try await model.reply(question: "昼休みは正午からです。何時に休みましょうか。", history: unrelated,
                                        knowledge: snapshot, choice: .local, isCurrent: { true })
        let suggestion = try await model.reply(question: "昼休みは正午からです。何時に休みましょうか？", history: unrelated,
                                               knowledge: snapshot, choice: .local, isCurrent: { true })
        let restoredQuestion = try await model.reply(
            question: "締め切りは金曜日です。いつまでに用意しますか。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        let unsupportedCapability = try await model.reply(
            question: "締め切りは金曜日です。いつまでに原本を用意しますか。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        let inventedTime = try await model.reply(
            question: "締め切りは金曜日です。いつまでに書類を用意しますか。", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard rest?.text == "正午から休みましょうか。", suggestion?.text == "正午から休みませんか。",
              restoredQuestion == nil, unsupportedCapability == nil, inventedTime == nil else {
            throw Check("the reply lost a timed suggestion, returned the question or assumed capability")
        }
        print("PASS explicit times are used to propose the requested action without assuming capability")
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
        for (preference, expected) in offerPreferences {
            let approval = try await model.reply(question: offer, history: unrelated + [.init(speaker: "自分", text: preference)],
                                                 knowledge: snapshot, choice: .local, isCurrent: { true })
            guard approval?.text == expected else { throw Check("the reply did not respect the user's stated preference") }
        }
        print("PASS same offer uses the user's prior preference without retaining unrelated history")
        for (question, expected) in [
            ("はじめに自己紹介をしてもいいですか。", "どうぞ、お願いします。"),
            ("最初に私が資料を説明しましょうか。", "ぜひ聞かせてください。"),
            ("先にこちらで議事録を共有しましょうか。", "議事録の共有をお願いします。"),
        ] {
            let approval = try await model.reply(question: question, history: unrelated, knowledge: snapshot,
                                                 choice: .local, isCurrent: { true })
            guard approval?.text == expected else { throw Check("the answer took over or repeated the offer") }
        }
        let falseAction = try await model.reply(question: "こちらで資料の画面を共有しましょうか。", history: [],
                                               knowledge: snapshot, choice: .local, isCurrent: { true })
        guard falseAction == nil else { throw Check("a completed action was discarded as if it were a courtesy") }
        let waiting = try await model.reply(question: "少し考えています。", history: [], knowledge: snapshot,
                                            choice: .local, isCurrent: { true })
        guard waiting == nil else { throw Check("empty compact answer did not wait") }
        print("PASS compact local replies wait, approve offers and never echo or take over the proposed action")

        for question in ["私が映像を映しましょうか。", "どんな仕事をしていますか。"] {
            let unrelated = try await model.reply(question: question, history: [], knowledge: snapshot,
                                                  choice: .local, isCurrent: { true })
            guard unrelated == nil else { throw Check("a role reversal or model instruction was displayed") }
        }
        let unverifiedReadiness = try await model.reply(question: "申込書を送ってもらえますか。", history: [],
            knowledge: snapshot, choice: .local, isCurrent: { true })
        guard unverifiedReadiness == nil else { throw Check("an unsupported claim of readiness was displayed") }
        let conflictingPreferences = [ConversationLine(speaker: "自分", text: "先に地図を見たいです。"),
                                      .init(speaker: "相手側", text: "先に写真を見たいです。")]
        for question in ["写真と地図のどちらを先に見たいですか。", "地図か写真、どちらを先に見たいですか。"] {
            let ownChoice = try await model.reply(question: question, history: conflictingPreferences, knowledge: snapshot,
                                                  choice: .local, isCurrent: { true })
            guard ownChoice?.text == "先に地図を見たいです。" else { throw Check("the user's recorded choice was lost") }
        }
        let tentativeChoice = try await model.reply(question: "今日は午前と午後のどちらに説明を聞きたいですか。",
            history: [.init(speaker: "相手側", text: "午後に説明を聞きたいです。")], knowledge: snapshot, choice: .local,
            isCurrent: { true })
        guard tentativeChoice?.text == "午前でお願いできますか。" else { throw Check("an unrecorded preference was asserted") }
        let factualChoice = try await model.reply(question: "次の会議の日程は午前と午後のどちらに決まりましたか。",
            history: [], knowledge: snapshot, choice: .local, isCurrent: { true })
        guard factualChoice == nil else { throw Check("the model guessed the answer to a factual choice") }
        print("PASS preference uses the user's statement; an unknown choice stays tentative and a fact is never guessed")

        let compactReason = try await model.reply(question: "example/wire#77 の変更理由は何ですか。", history: [],
                                                  knowledge: snapshot, choice: .local, isCurrent: { true })
        guard compactReason?.text == "再試行回数は1回ですが、理由はこの資料では確認できません。",
              compactReason?.citations.first?.hasPrefix(noReason.path) == true else {
            throw Check("the only source was not reconstructed from the supporting quote")
        }
        print("PASS compact reply restores the single legitimate citation while reporting an unconfirmed reason")
        let hurried = try await model.reply(
            question: "資料を後で送ってもらえますか？", history: unrelated,
            knowledge: snapshot, choice: .local, isCurrent: { true }
        )
        guard hurried == nil else { throw Check("the response changed the requested deadline") }
        for (question, answer) in [
            ("参考資料を後ほど送っていただけますか。", "参考資料は後ほどお送りします。"),
            ("添付ファイルを確認してもらえますか。", "どのファイルか教えていただけますか。"),
            ("資料を後で送ってもらえますか。", "資料は後ほどお送りします。"),
            ("追加資料を後で送ってもらえますか。", "どの資料を送りますか？"),
        ] {
            let reply = try await model.reply(question: question, history: unrelated, knowledge: snapshot,
                                              choice: .local, isCurrent: { true })
            guard reply?.text == answer else {
                throw Check("the answer returned the same request or rejected a legitimate clarification")
            }
        }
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

    // Check the selected live model with synthetic references.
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

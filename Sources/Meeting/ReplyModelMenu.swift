// Choose the reply model from the icon's menu.
import AppKit

@MainActor final class ReplyModelMenu {
    private static let currentKey = "replyModel"
    private static let recentKey = "recentReplyModels"
    // Start with the fastest and the best models of the December 2026 comparison.
    private static let initial = [
        HostedModel(id: "openai/gpt-6.2-sol", name: "GPT-6.2 Sol", effort: "low"),
        HostedModel(id: "anthropic/claude-opus-5.6", name: "Claude Opus 5.6", effort: "low"),
    ]

    private(set) var current: ModelChoice
    private let configured: ModelChoice
    private var recent: [HostedModel]
    private var listings: [ModelListing] = []
    private var trial: Task<Void, Never>?
    var load: (() async throws -> [ModelListing])?
    var use: ((ModelChoice) async throws -> (choice: ModelChoice, note: String))?
    var report: ((String) -> Void)?
    var costs: ReplyCosts?

    // Restore the last choice, or start with the configured model.
    init(configured: ModelChoice) {
        self.configured = configured
        let defaults = UserDefaults.standard
        recent = defaults.data(forKey: Self.recentKey).flatMap { try? JSONDecoder().decode([HostedModel].self, from: $0) } ?? Self.initial
        let saved = defaults.string(forKey: Self.currentKey)
        current = saved == "local" ? .local : recent.first { $0.id == saved }.map(Self.hosted) ?? configured
    }

    // Request a listed or saved model from the provider chosen for it.
    private static func hosted(_ model: HostedModel) -> ModelChoice {
        .hosted(model.served(by: .preferred(for: model.id)))
    }

    // Offer recent models first and every other model behind a submenu.
    func item() -> NSMenuItem {
        let menu = NSMenu()
        // Add a model and mark the one in use.
        func add(_ choice: ModelChoice) {
            let item = FloatingMenuItem(choice.name) { self.choose(choice) }
            item.state = choice == current ? .on : .off
            menu.addItem(item)
        }
        add(.local)
        if case .openAI = configured { add(configured) }
        recent.map(Self.hosted).forEach(add)
        menu.addItem(.separator())
        let others = NSMenuItem(title: "ほかのモデル", action: nil, keyEquivalent: "")
        others.submenu = catalog()
        menu.addItem(others)
        menu.addItem(.separator())
        let destination = NSMenuItem(title: "OpenAIのモデルの送り先（" + ModelProvider.forOpenAIModels.rawValue + "）", action: nil, keyEquivalent: "")
        destination.submenu = NSMenu()
        for (provider, title) in [(ModelProvider.openAI, "OpenAIに直接（ChatGPT ProのAPI枠を使えます）"), (.openRouter, "OpenRouter（残高から払います）")] {
            let item = FloatingMenuItem(title) { self.send(to: provider) }
            item.state = provider == .forOpenAIModels ? .on : .off
            destination.submenu?.addItem(item)
        }
        menu.addItem(destination)
        for provider in [ModelProvider.openAI, .openRouter] {
            menu.addItem(FloatingMenuItem(provider.rawValue + "のキーを登録…") {
                guard self.askForKey(to: provider) else { return }
                if case let .hosted(model) = self.current, model.provider == provider { self.choose(self.current) }
                else { self.report?(provider.rawValue + "のキーを登録しました") }
            })
        }
        if let costs {
            menu.addItem(.separator())
            let total = (try? costs.monthTotal()).map { "$" + String(format: "%.2f", $0) } ?? "読み取れません"
            menu.addItem(FloatingMenuItem("今月の費用（自腹の場合）　" + total) {
                if !NSWorkspace.shared.open(costs.file) { self.report?("費用の記録はまだありません") }
            })
        }
        let item = NSMenuItem(title: "返答案のモデル（" + current.name + "）", action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    // List the available models by company, loading them the first time.
    private func catalog() -> NSMenu {
        let menu = NSMenu()
        guard listings.isEmpty else { fill(menu); return menu }
        menu.addItem(withTitle: "一覧を読み込み中…", action: nil, keyEquivalent: "")
        Task {
            do {
                listings = try await load?() ?? []
                fill(menu)
            } catch { menu.item(at: 0)?.title = "一覧を読み込めません（" + error.localizedDescription + "）" }
        }
        return menu
    }

    // Group the models by company.
    private func fill(_ menu: NSMenu) {
        menu.removeAllItems()
        for (vendor, models) in Dictionary(grouping: listings, by: \.vendor).sorted(by: { $0.key.localizedStandardCompare($1.key) == .orderedAscending }) {
            let group = NSMenu()
            group.addItem(withTitle: "100万トークンあたりの料金（入力 / 出力）", action: nil, keyEquivalent: "")
            for listing in models {
                group.addItem(FloatingMenuItem(listing.model.name + "　" + listing.price) { self.choose(Self.hosted(listing.model)) })
            }
            let item = NSMenuItem(title: vendor, action: nil, keyEquivalent: "")
            item.submenu = group
            menu.addItem(item)
        }
    }

    // Change where OpenAI's models are requested, trying it first when one is in use.
    private func send(to provider: ModelProvider) {
        guard trial == nil, provider != .forOpenAIModels else { return }
        let switched = { ModelProvider.forOpenAIModels = provider }
        if case let .hosted(model) = current, ModelProvider.openAIServes(model.id) {
            choose(.hosted(model.served(by: provider)), then: switched)
        } else {
            switched()
            report?("OpenAIのモデルの送り先を" + provider.rawValue + "に切り替えました")
        }
    }

    // Switch once a hosted model has answered a trial, dropping the trial when another model is chosen.
    private func choose(_ choice: ModelChoice, then finish: (() -> Void)? = nil) {
        var label = choice.name
        if case let .hosted(model) = choice {
            guard model.provider.hasKey || askForKey(to: model.provider) else { return }
            label = model.provider.rawValue + "の " + model.name
        }
        trial?.cancel()
        if choice.judgesReplies { report?(label + " を試しています") }
        trial = Task {
            defer { if !Task.isCancelled { trial = nil } }
            do {
                // Save the price found while trying the model, so costs can be recorded without looking it up again.
                let (choice, note) = try await use?(choice) ?? (choice, "")
                current = choice
                finish?()
                let defaults = UserDefaults.standard
                switch choice {
                case .local: defaults.set("local", forKey: Self.currentKey)
                case .openAI: defaults.removeObject(forKey: Self.currentKey)
                case let .hosted(model):
                    recent = Array(([model] + recent.filter { $0.id != model.id }).prefix(6))
                    defaults.set(try JSONEncoder().encode(recent), forKey: Self.recentKey)
                    defaults.set(model.id, forKey: Self.currentKey)
                }
                report?("返答案を " + label + " に切り替えました" + note)
            } catch {
                guard !Task.isCancelled else { return }
                report?(label + " には切り替えられません（" + error.localizedDescription + "）")
            }
        }
    }

    // Ask for a key without showing it. The menu runs this outside the main queue so recording continues.
    private func askForKey(to provider: ModelProvider) -> Bool {
        let alert = NSAlert()
        alert.messageText = provider.rawValue + "のキーを登録"
        alert.informativeText = """
        キーはこのMacのキーチェーンに保存します。
        このキーを使うモデルを選ぶと、相手の発言と直近の会話の文字、外部への送信を許可した資料が、\
        \(provider == .openAI ? "OpenAIに直接" : "OpenRouterを通してモデルの提供元に")送られます。録音した音声は送りません。
        """
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = provider.keyPrefix + "…"
        alert.accessoryView = field
        alert.addButton(withTitle: "登録")
        alert.addButton(withTitle: "キャンセル")
        alert.window.initialFirstResponder = field
        // The paste shortcut works only while the application has a menu that defines it.
        let edit = NSMenuItem()
        edit.submenu = NSMenu(title: "編集")
        edit.submenu?.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        NSApp.mainMenu = NSMenu()
        NSApp.mainMenu?.addItem(edit)
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        do {
            try provider.saveKey(field.stringValue)
            return true
        } catch {
            report?(error.localizedDescription)
            return false
        }
    }
}

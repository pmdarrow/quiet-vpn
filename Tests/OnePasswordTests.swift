import AppKit
import WebKit

func testOnePassword() {
    // Shapes copied from the command-line tool, with made-up values.
    check(try! OnePassword.accounts(Data(#"[{"url":"my.1password.com","email":"a@b.c","user_uuid":"U","account_uuid":"A1"},{"account_uuid":"A2"}]"#.utf8))
            == [.init(id: "A1", email: "a@b.c", address: "my.1password.com"), .init(id: "A2", email: "", address: "")], "1Password accounts")
    let list = """
    [{"id":"i1","title":"Work","vault":{"id":"v1","name":"Private"},"urls":[{"primary":true,"href":"https://accounts.google.com/x"}],"additional_information":"User@Example.com"},
     {"id":"i2","title":"No scheme","vault":{"id":"v1"},"urls":[{"href":"google.com"}],"additional_information":"b@example.com"},
     {"id":"i3","title":"Google","vault":{"id":"v1"},"urls":[{"href":"https://google.com.evil.test"}],"additional_information":"c@example.com"},
     {"id":"i4","title":"Google","vault":{"id":"v1"},"urls":[{"href":"https://notgoogle.com"}],"additional_information":"d@example.com"},
     {"id":"i5","title":"Google","vault":{"id":"v1"},"urls":[{"href":"https://google.com"}],"additional_information":"—"},
     {"id":"i6","title":"Other","vault":{"id":"v1"}}]
    """
    let found = try! OnePassword.choices(Data(list.utf8), account: "A1")
    check(found.map(\.item.id) == ["i1", "i2"] && found.map(\.user) == ["user@example.com", "b@example.com"], "offer only Google logins")
    check(found[0].item == OnePasswordItem(account: "A1", vault: "v1", id: "i1") && found[0].vault == "Private", "where the login is")

    testOnePasswordCommands(found[0])
    for (text, kind) in [("[ERROR] authorization prompt dismissed, please try again", OnePassword.Problem.declined),
                         ("[ERROR] authorization timeout", .slow), ("[ERROR] account is not signed in", .disconnected),
                         ("[ERROR] connecting to desktop app: not running", .disconnected), ("[ERROR] \"x\" isn't an item", .failed),
                         ("[ERROR] no one-time password field", .noCode), ("[ERROR] field password missing", .noPassword)] {
        check(OnePassword.problem(text) == kind, "1Password error: \(text)")
    }
    let suite = "me.pmdarrow.QuietVPN.OnePasswordTests", store = UserDefaults(suiteName: suite)!
    found[0].item.save(store)
    check(OnePasswordItem.saved(store) == found[0].item, "keep the chosen item")
    OnePasswordItem.delete(store)
    check(OnePasswordItem.saved(store) == nil, "forget the chosen item")
    store.removePersistentDomain(forName: suite)
    testOnePasswordPages(found[0].item)
    testSignInChoice()
}

// Exercise the CLI boundary without opening a vault. No command may return an entire login.
private func testOnePasswordCommands(_ choice: OnePassword.Choice) {
    @MainActor final class Replies {
        var name = "User@example.com", password = " p w \n", digits = "012345\n", purpose = "PASSWORD"
    }
    let user = ["read", "op://v1/i1/username", "--account", "A1", "--no-newline"]
    let purpose = ["read", "op://v1/i1/password?attribute=purpose", "--account", "A1", "--no-newline"]
    let password = ["read", "op://v1/i1/password", "--account", "A1", "--no-newline"]
    let code = ["item", "get", "i1", "--vault", "v1", "--account", "A1", "--otp"]
    var complete = false
    Task { @MainActor in
        defer { complete = true }
        var calls = [[String]](), discarded = [Bool]()
        let replies = Replies()
        let reader = OnePassword { args, discard in
            calls.append(args)
            discarded.append(discard)
            if args == user { return Data(replies.name.utf8) }
            if args == purpose { return Data(replies.purpose.utf8) }
            if args == password { return Data(replies.password.utf8) }
            if args == code { return discard ? Data() : Data(replies.digits.utf8) }
            fatalError("Unexpected 1Password command")
        }
        let item = choice.item
        func read(_ factor: OnePassword.Factor) async -> String? {
            calls = []
            discarded = []
            return try? await reader.read(factor, in: item, expected: choice.user)
        }
        do { try await reader.validate(choice) } catch { fatalError("Setup validation failed") }
        check(calls == [user, purpose, code] && discarded == [false, false, true], "setup receives neither password nor code")
        for invalid in ["", "NOTES"] {
            calls = []
            replies.purpose = invalid
            let valid: Void? = try? await reader.validate(choice)
            check(valid == nil && calls == [user, purpose], "stop when password metadata is missing or unexpected")
        }
        replies.purpose = "PASSWORD"
        check(await read(.password) == replies.password, "preserve password whitespace")
        check(calls == [user, password] && discarded == [false, false], "password step never asks for a code")
        check(await read(.code) == "012345", "preserve leading zero")
        check(calls == [user, code] && discarded == [false, false], "code step never asks for a password or OTP seed")
        for bad in ["", "not a code", "123456\nmore", "1234567"] {
            replies.digits = bad
            check(await read(.code) == nil, "reject malformed code without a fallback")
        }
        replies.password = ""
        check(await read(.password) == nil, "reject an empty password")
        replies.name = "different@example.com"
        calls = []
        let valid: Void? = try? await reader.validate(choice)
        check(valid == nil && calls == [user], "ignore a stale login summary during setup")
        for factor in [OnePassword.Factor.password, .code] {
            let result = await read(factor)
            check(result == nil && calls == [user], "account mismatch stops before a secret is read")
        }
        calls = []
        for bad in ["", "../other", "id?attribute=value", "--help", "bad#field"] {
            let invalid = OnePasswordItem(account: item.account, vault: item.vault, id: bad)
            let result = try? await reader.read(.code, in: invalid, expected: choice.user)
            check(result == nil && calls.isEmpty, "reject malformed item ID before launching the CLI")
        }
        reader.cancel()
        let result = await read(.password)
        check(result == nil && calls.isEmpty, "no additional commands after cancellation")
    }
    let end = Date(timeIntervalSinceNow: 5)
    while !complete && Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    check(complete, "CLI checks completed")
}

// Clicks through the real dialog, with 1Password's answers made up.
private func testSignInChoice() {
    typealias Problem = OnePassword.Problem
    final class Reader: LoginReader {
        let names: [OnePassword.Account]
        var logins = [String: [OnePassword.Choice]](), problems = [String: Problem](), unreadable = [String: Problem]()
        var noCode = Set<String>(), approvals = [String](), reads = [String](), listing: Problem?, cancelled = false
        var pause = 0.0, onAsk: (() -> Void)?
        init(_ names: [OnePassword.Account]) { self.names = names }
        func accounts() async throws -> [OnePassword.Account] {
            if let listing { throw listing }
            return names
        }
        func choices(in account: OnePassword.Account) async throws -> [OnePassword.Choice] {
            await MainActor.run { approvals.append(account.id); onAsk?() }
            if pause > 0 { try? await Task.sleep(for: .seconds(pause)) }
            if cancelled { throw Problem.declined }
            if let problem = problems[account.id] { throw problem }
            return logins[account.id] ?? []
        }
        func validate(_ choice: OnePassword.Choice) async throws {
            let item = choice.item
            reads.append(item.id)
            if let problem = unreadable[item.id] { throw problem }
            if noCode.contains(item.id) { throw Problem.noCode }
        }
        func cancel() { cancelled = true }
    }
    func login(_ account: String, _ id: String, _ user: String, _ title: String = "Google") -> OnePassword.Choice {
        .init(item: .init(account: account, vault: "v", id: id), title: title, user: user, vault: "Work")
    }
    let store = UserDefaults.standard, previous = SignInWindow.remembered, oldItem = OnePasswordItem.saved(store), oldKey = Passkey.saved(store)
    let oldMethod = GoogleMethod.current()
    defer {
        if let previous { SignInWindow.remember(previous) } else { SignInWindow.forget() }
        if let oldItem { oldItem.save(store) } else { OnePasswordItem.delete(store) }
        if let oldKey { oldKey.save(store) } else { Passkey.delete(store) }
        oldMethod?.use()
    }
    final class Dialog {
        let choice: SignInChoice, window: NSWindow
        var outcome: SignInChoice.Outcome?, seen = [String]()
        var answer = "Cancel", asked = [String](), opened = [URL]()
        // Starts from nothing set up, unless told which methods are.
        init(_ reader: Reader, _ account: String?, item: OnePasswordItem? = nil, key: Passkey? = nil, using: GoogleMethod? = nil) {
            if let item { item.save() } else { OnePasswordItem.delete() }
            if let key { key.save() } else { Passkey.delete() }
            using?.use()
            SignInWindow.forget()
            weak var dialog: Dialog?
            let before = Set(NSApplication.shared.windows)
            choice = SignInChoice(offered: true, account: account, reader: reader, confirm: { question in
                question.layout()
                dialog?.asked = [question.messageText, question.informativeText] + question.buttons.map(\.title)
                let index = question.buttons.firstIndex { $0.title == dialog?.answer }!
                return .init(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + index)
            }, open: { dialog?.opened.append($0) })
            window = NSApplication.shared.windows.first { !before.contains($0) }!
            choice.onChoose = { [unowned self] in outcome = $0 }
            reader.onAsk = { [unowned self] in seen += texts }
            dialog = self
            choice.show()
            if using == nil { press("1Password") }
        }
        func remove(_ method: GoogleMethod, _ answer: String) {
            self.answer = answer
            views.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Remove \(method.name)" }!.performClick(nil)
        }
        func removable(_ method: GoogleMethod) -> Bool { views.contains { $0.accessibilityLabel() == "Remove \(method.name)" } }
        func chosen(_ method: GoogleMethod) -> Bool { button(method.name).state == .on }
        private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        private var views: [NSView] { all(window.contentView!).filter { !$0.isHiddenOrHasHiddenAncestor } }
        var picker: NSPopUpButton? { views.compactMap { $0 as? NSPopUpButton }.first }
        var texts: [String] { views.compactMap { ($0 as? NSTextField)?.stringValue } }
        func says(_ text: String) -> Bool { texts.contains(text) }
        func button(_ title: String) -> NSButton { views.compactMap { $0 as? NSButton }.first { $0.title == title }! }
        func press(_ title: String) { button(title).performClick(nil) }
        // Press Continue and wait for a question, a problem, or the end.
        func proceed() {
            press("Continue")
            let end = Date(timeIntervalSinceNow: 5)
            repeat { wait(0.02) } while Date() < end && window.isVisible && !button("Continue").isEnabled
        }
        func wait(_ seconds: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }
        var saved: String? { OnePasswordItem.saved()?.id }
        // Every ending leaves either a finished setup or a dialog you can use again.
        func stuck() -> Bool { window.isVisible ? !button("Continue").isEnabled : outcome == nil }
    }
    let home = OnePassword.Account(id: "home", email: "me@home.test", address: "my.1password.com")
    let work = OnePassword.Account(id: "work", email: "User@example.com", address: "work.1password.com")
    let me = "user@example.com"
    let shared = [login("work", "s1", "team@example.com"), login("work", "s2", "ads@example.com")]

    // The work account matches the address but only holds shared logins. Yours is in the other account.
    for names in [[home, work], [work, home]] {
        let reader = Reader(names)
        reader.logins = ["work": shared, "home": [login("home", "h1", "me@home.test"), login("home", "h2", me)]]
        let dialog = Dialog(reader, me)
        check(dialog.window.level == .floating, "stay in front of other apps")
        dialog.proceed()
        check(dialog.outcome == .ready && dialog.saved == "h2", "find the login in the second account without asking")
        check(reader.approvals == ["work", "home"] && reader.reads == ["h2"], "validate only the matching login once")
        check(dialog.seen.contains("Checking work.1password.com…")
                && dialog.seen.contains("Not in work.1password.com. Checking my.1password.com, which needs its own approval…"), "say why it asks again")
        check(!dialog.seen.contains { $0.contains("team@") || $0.contains("ads@") }, "never show other people's logins")
        check(SignInWindow.remembered == me, "remember whose login it is")
    }

    // Stop once it's found.
    let direct = Reader([home, work])
    direct.logins = ["work": shared + [login("work", "w1", me)], "home": [login("home", "h2", me)]]
    let first = Dialog(direct, me)
    first.proceed()
    check(first.outcome == .ready && first.saved == "w1" && direct.approvals == ["work"], "one approval when the likeliest account has it")

    // One account needs no account names.
    let single = Reader([work])
    single.logins = ["work": shared + [login("work", "w1", me)]]
    let alone = Dialog(single, me)
    alone.proceed()
    check(alone.outcome == .ready && alone.saved == "w1" && alone.seen.contains("Waiting for 1Password…"), "one account")

    // An account that is declined, locked, signed out or slow doesn't hide a login in the other one.
    for problem in [Problem.declined, .failed, .disconnected, .slow] {
        let reader = Reader([work, home])
        reader.problems = ["work": problem]
        reader.logins = ["home": [login("home", "h2", me)]]
        let dialog = Dialog(reader, me)
        dialog.proceed()
        check(dialog.outcome == .ready && dialog.saved == "h2", "carry on after \(problem)")
        check(dialog.seen.contains("Couldn't use work.1password.com. Checking my.1password.com, which needs its own approval…"), "say it carried on")
    }

    // Declined where the login is: say which account, and let Continue try again.
    let retry = Reader([work, home])
    retry.logins = ["work": shared, "home": [login("home", "h2", me)]]
    retry.problems = ["home": .declined]
    let again = Dialog(retry, me)
    again.proceed()
    check(again.says("my.1password.com: \(Problem.declined.description)") && again.picker == nil && !again.stuck(), "name the account that was declined")
    retry.problems = [:]
    again.proceed()
    check(again.outcome == .ready && again.saved == "h2", "try again after declining")

    // Nowhere to be found: no list of other people's logins, and nothing saved.
    for (names, logins) in [([work, home], ["work": shared]), ([work], ["work": shared]), ([work, home], [:]), ([work], [:])] {
        let reader = Reader(names)
        reader.logins = logins
        let dialog = Dialog(reader, me)
        dialog.proceed()
        check(dialog.says("1Password has no Google login for \(me). Check that the item's username is that address and its website is google.com.")
                && dialog.picker == nil && dialog.saved == nil && reader.reads.isEmpty && !dialog.stuck(), "say the login is missing")
        dialog.press("Sign In Manually")
        check(dialog.outcome == .notNow, "leave without 1Password")
    }

    // An incomplete copy doesn't hide a complete one, in the same account or the other.
    for place in ["work", "home"] {
        for problem in [Problem.noCode, .noPassword, .failed] {
            let reader = Reader([work, home])
            reader.logins = ["work": [login("work", "bad", me)]]
            reader.logins[place, default: []].append(login(place, "good", me))
            if problem == .noCode { reader.noCode = ["bad"] } else { reader.unreadable = ["bad": problem] }
            let dialog = Dialog(reader, me)
            dialog.proceed()
            check(dialog.outcome == .ready && dialog.saved == "good", "skip a copy with \(problem)")
        }
    }
    let bare = Reader([work])
    bare.logins = ["work": [login("work", "w1", me)]]
    bare.noCode = ["w1"]
    let missing = Dialog(bare, me)
    missing.proceed()
    check(missing.says(Problem.noCode.description) && missing.saved == nil && !missing.stuck(), "say the 2FA code is missing")

    // Several complete copies: only yours are offered.
    let several = Reader([work, home])
    several.logins = ["work": shared + [login("work", "w1", me, "Old"), login("work", "w2", me, "New")]]
    let pick = Dialog(several, me)
    pick.proceed()
    check(pick.says("Which login do you use for the VPN?") && pick.picker?.itemTitles == ["\(me) — Old (Work)", "\(me) — New (Work)"]
            && pick.outcome == nil, "choose between your own logins")
    pick.picker?.selectItem(at: 1)
    several.unreadable = ["w2": .declined]
    pick.proceed()
    check(pick.says(Problem.declined.description) && pick.picker?.indexOfSelectedItem == 1 && !pick.stuck(), "keep your choice after a problem")
    several.unreadable = [:]
    pick.proceed()
    check(pick.outcome == .ready && pick.saved == "w2" && several.approvals == ["work"], "use the login you picked")

    // Without an expected address, every account's logins are offered.
    let unknown = Reader([work, home])
    unknown.logins = ["work": [login("work", "w1", me)], "home": [login("home", "h1", "me@home.test")]]
    let open = Dialog(unknown, nil)
    open.proceed()
    check(open.picker?.numberOfItems == 2 && open.outcome == nil, "ask when the address isn't known")
    open.press("Passkey")
    check(open.picker == nil, "switching to a passkey hides the question")
    open.press("1Password")
    check(open.picker == nil && !open.stuck(), "switching back starts over")
    open.window.close()
    for logins in [[login("work", "w1", me)], []] {
        let reader = Reader([work])
        reader.logins = ["work": logins]
        let dialog = Dialog(reader, nil)
        dialog.proceed()
        check(logins.isEmpty ? dialog.says("1Password has no login for google.com.") && !dialog.stuck() : dialog.outcome == .ready, "one or no login, address not known")
    }

    // Two accounts at the same address are told apart by email.
    let partner = OnePassword.Account(id: "partner", email: "partner@home.test", address: "my.1password.com")
    let pair = Reader([home, partner])
    pair.logins = ["partner": [login("partner", "p1", me)]]
    let twins = Dialog(pair, me)
    twins.proceed()
    check(twins.outcome == .ready && twins.seen.contains("Not in me@home.test. Checking partner@home.test, which needs its own approval…"), "tell similar accounts apart")

    // 1Password isn't there at all.
    for problem in [Problem.missing, .disconnected] {
        let reader = Reader([])
        reader.listing = problem
        let dialog = Dialog(reader, me)
        dialog.proceed()
        check(dialog.says(problem.description) && reader.approvals.isEmpty && !dialog.stuck(), "say what 1Password needs")
    }

    // Closing the dialog during a request ends the search, saves nothing and asks for nothing more.
    let slow = Reader([work, home])
    slow.logins = ["work": [login("work", "w1", me)], "home": [login("home", "h2", me)]]
    slow.pause = 0.2
    let closed = Dialog(slow, me)
    closed.press("Continue")
    closed.wait(0.08)
    check(!closed.button("Continue").isEnabled && closed.button("Sign In Manually").isEnabled, "only leaving works during a request")
    closed.press("Sign In Manually")
    closed.wait(0.5)
    check(closed.outcome == .notNow && closed.saved == nil && slow.approvals == ["work"] && !closed.window.isVisible, "stop when closed")

    // First time: nothing in use, nothing to remove.
    let fresh = Dialog(Reader([work]), me)
    let firstTime = "Google checks it's you about once a week. Set this up once to skip typing your password and 2FA code."
    check(fresh.says(firstTime) && !fresh.says("In use") && !fresh.says("Ready") && GoogleMethod.allCases.allSatisfy { !fresh.removable($0) }, "first time")
    fresh.window.close()

    // One set up: only that one can be removed, and there's nothing to continue to.
    let key = Passkey(id: Data([1]), user: Data([2]), key: Data([3])), item = mineItem()
    for method in GoogleMethod.allCases {
        let reader = Reader([work])
        let dialog = Dialog(reader, me, item: method == .onePassword ? item : nil, key: method == .passkey ? key : nil, using: method)
        let other: GoogleMethod = method == .passkey ? .onePassword : .passkey
        check(dialog.chosen(method) && dialog.says("In use") && !dialog.says("Ready"), "show which is in use")
        check(dialog.removable(method) && !dialog.removable(other) && !dialog.button("Continue").isEnabled, "only remove what's set up")
        dialog.press(other.name)
        check(dialog.button("Continue").isEnabled && dialog.removable(method), "set up the other one")
        dialog.press(method.name)
        dialog.remove(method, "Cancel")
        check(GoogleMethod.current() == method && dialog.says("In use") && dialog.opened.isEmpty, "changing your mind keeps it")
        dialog.remove(method, "Remove")
        check(dialog.asked.last == "Cancel" && dialog.asked[1].hasSuffix("You can choose again the next time Google asks."), "say what happens next")
        check(GoogleMethod.current() == nil && !method.isReady() && dialog.opened.isEmpty, "remove it")
        check(dialog.window.isVisible && dialog.says(firstTime) && dialog.chosen(.passkey) && !dialog.stuck(), "start over in the same dialog")
        dialog.window.close()
        check(dialog.outcome == .notNow && reader.approvals.isEmpty, "removing never asks 1Password")
    }

    // Both set up: switch either way without setting anything up again, and remove either.
    for method in GoogleMethod.allCases {
        let other: GoogleMethod = method == .passkey ? .onePassword : .passkey, reader = Reader([work])
        let both = Dialog(reader, me, item: item, key: key, using: method)
        check(both.chosen(method) && both.says("In use") && both.says("Ready") && both.removable(method) && both.removable(other)
                && !both.button("Continue").isEnabled, "both set up")
        both.press(other.name)
        both.press("Continue")
        check(both.outcome == .ready && GoogleMethod.current() == other && Passkey.saved() == key && OnePasswordItem.saved() == item
                && reader.approvals.isEmpty, "switch and keep both")
        let unused = Dialog(reader, me, item: item, key: key, using: method)
        unused.remove(other, "Remove")
        check(GoogleMethod.current() == method && !other.isReady() && unused.chosen(method) && !unused.says("Ready")
                && !unused.asked[1].contains("instead") && !unused.asked[1].contains("next time"), "remove the one not in use")
        unused.window.close()
        let used = Dialog(reader, me, item: item, key: key, using: method)
        used.remove(method, "Remove")
        check(used.asked[1].hasSuffix("It will use \(other == .passkey ? "your passkey" : "1Password") instead."), "say what takes over")
        check(GoogleMethod.current() == other && used.chosen(other) && used.says("In use") && !used.button("Continue").isEnabled, "the other one takes over")
        used.window.close()
    }

    // Only the passkey has something to clean up at Google.
    let google = Dialog(Reader([work]), me, item: item, key: key, using: .passkey)
    google.remove(.onePassword, "Remove")
    check(google.asked.dropFirst(2) == ["Remove", "Cancel"] && google.asked[1].contains("Nothing changes in 1Password."), "nothing to do in 1Password")
    google.remove(.passkey, "Remove and Open Google Settings")
    check(google.opened.map(\.absoluteString) == ["https://myaccount.google.com/signinoptions/passkeys?authuser=user@example.com"]
            && Passkey.saved() == nil, "open the right account's passkeys")
    google.window.close()

    // Setting up 1Password keeps the passkey, and a login that has moved can be found again.
    let added = Reader([work, home])
    added.logins = ["home": [login("home", "h2", me)]]
    let add = Dialog(added, me, item: item, key: key, using: .passkey)
    add.remove(.onePassword, "Remove")
    add.press("1Password")
    add.proceed()
    check(add.outcome == .ready && add.saved == "h2" && GoogleMethod.current() == .onePassword && Passkey.saved() == key, "set up 1Password next to a passkey")
}

private func mineItem() -> OnePasswordItem { .init(account: "work", vault: "v", id: "w1") }

// The whole hidden sign-in, on pages built like Google's.
private func testOnePasswordPages(_ item: OnePasswordItem) {
    let profile = Data("# OVPN_FRIENDLY_PROFILE_NAME=user@example.com@my-team.openvpn.com".utf8)
    let previous = SignInWindow.remembered
    SignInWindow.remember("user@example.com")
    defer { if let previous { SignInWindow.remember(previous) } else { SignInWindow.forget() } }
    final class Case {
        var window: SignInWindow!, view: WKWebView!, reads = 0, calls = [String?]()
        var title: String { view.title ?? "" }
    }
    // Password, then a phone prompt, then the list of choices, then the code. Like Google, the address
    // changes before the page does, and pressing the old page's button goes the wrong way.
    func page(_ shown: String) -> String { """
        <body><div>\(shown)</div><div id=box></div><script>
        let seen = '', early = 0;
        const go = (path, html) => { history.pushState(null, '', '/v3/signin/challenge/' + path);
          setTimeout(() => document.getElementById('box').innerHTML = html, 1200) };
        const wrong = () => { document.title = 'pressed the old button' };
        const password = () => { seen += document.querySelector('input').value + ',';
          go('dp', "<button onclick='other()'>Try another way</button>") };
        // Google's page can miss the first press while it's still loading.
        const other = () => early++ && go('selection', "<div data-challengetype=6 onclick='code()'>Get a code</div>");
        const code = () => go('totp', "<input type=tel name=totpPin id=totpPin><div id=totpNext><button onclick='finish()'>Next</button></div>");
        const finish = () => { document.title = seen + document.querySelector('input').value };
        document.getElementById('box').innerHTML = "<input type=password name=Passwd><div id=passwordNext><button onclick='password()'>Next</button></div><button onclick='wrong()'>Try another way</button>";
        </script>
        """ }
    func start(_ shown: String, _ user: @escaping () throws -> String) -> Case {
        let made = Case()
        let start = Login(message: "OPEN_URL:https://accounts.google.com/v3/signin/challenge/pwd", profile: profile)!
        let reader = OnePassword { [unowned made] args, _ in
            made.reads += 1
            if args[1].hasSuffix("/username") { return Data(try user().utf8) }
            if args[1].hasSuffix("/password") { return Data("p w".utf8) }
            if args.last == "--otp" { return Data("123456\n".utf8) }
            fatalError("Unexpected sign-in command")
        }
        made.window = SignInWindow(login: start, store: .nonPersistent(), passkey: nil, item: item,
                                   onePassword: reader) { [unowned made] view, url in
            made.view = view
            view.loadSimulatedRequest(URLRequest(url: url), responseHTML: page(shown))
        }
        made.window.onApproval = { [unowned made] in made.calls.append($0) }
        made.window.load(visible: false)
        return made
    }
    let good = start("user@example.com") { "user@example.com" }
    let declined = start("user@example.com") { throw OnePassword.Problem.declined }
    let other = start("someone@example.com") { "user@example.com" }
    let mixed = start("user@example.com") { "b@example.com" }
    let end = Date(timeIntervalSinceNow: 15)
    while Date() < end, good.title.isEmpty || ![declined, other, mixed].allSatisfy({ $0.window.isVisible }) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
    }
    check(good.title == "p w,123456", "answer with the password and code")
    let behind = good.view.window
    check(behind?.isVisible == true && behind?.alphaValue == 0 && behind?.ignoresMouseEvents == true && behind?.canBecomeKey == false,
          "keep Google's page running in a window you can't see")
    check(declined.view.window?.alphaValue == 1 && declined.view.window?.ignoresMouseEvents == false
            && declined.view.window?.canBecomeKey == true, "a window that needs you can be seen and used")
    check(!good.window.isVisible && good.reads == 4, "check the account and read just one field per step")
    check(good.calls.first == "1Password" && good.calls.last == .some(nil), "say when 1Password is waiting")
    check(declined.window.isVisible && declined.reads == 1, "show the page when 1Password declines")
    check(other.window.isVisible && other.reads == 0, "never ask 1Password for another account on the page")
    check(mixed.window.isVisible && mixed.reads == 1, "never read secrets from another account's login")
    for item in [declined, other, mixed] { check(item.title.isEmpty, "nothing filled in") }
    for item in [good, declined, other, mixed] { item.window.finish() }
}

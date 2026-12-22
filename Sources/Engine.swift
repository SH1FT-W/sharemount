import AppKit
import Combine
import Network

/// Hält alle Freigaben verbunden: prüft beim Start, nach dem Aufwachen,
/// bei Netzwerkwechsel und regelmäßig (Standard: jede Minute).
@MainActor
final class Engine: ObservableObject {
    @Published private(set) var shares: [Share] = []
    @Published private(set) var status: [UUID: ShareStatus] = [:]
    @Published private(set) var usage: [UUID: Usage] = [:]
    @Published private(set) var connectedSince: [UUID: Date] = [:]
    @Published private(set) var events: [UUID: [ShareEvent]] = [:]
    @Published private(set) var isChecking = false
    @Published private(set) var lastCheck: Date?
    /// Erst verbinden, wenn WLAN oder LAN wirklich steht (beim Anmelden ist das Netz oft noch nicht da –
    /// sonst scheitert der erste Versuch und die Wartezeit wächst unnötig).
    @Published private(set) var networkReady = false
    /// Ein Ordner unter /Volumes, der root gehört und den sauberen Pfad blockiert (nur mit sudo zu löschen).
    @Published private(set) var blockedPaths: [UUID: String] = [:]
    /// Mount liegt auf „Name-1“, obwohl „Name“ frei ist → Hinweis mit „Pfad korrigieren“.
    @Published private(set) var misplaced: [UUID: String] = [:]
    /// Disconnect was refused because files on the share are open → notice with "Disconnect Anyway".
    @Published private(set) var inUse: Set<UUID> = []
    /// Wo das Passwort je Freigabe liegt (gecacht – Schlüsselbund-Abfragen nicht bei jedem Rendern).
    @Published private(set) var credentialState: [UUID: Credentials] = [:]

    /// shares.json is there but cannot be read (not delivered by iCloud Drive yet, or damaged). Until it can be,
    /// the list must not be changed: saving would replace every share in the file, on all Macs.
    @Published private(set) var listUnreadable = false

    private var busy: Set<UUID> = []
    private var mountingHosts: Set<String> = []
    private var manuallyDisconnected: Set<UUID> = []
    /// Passwort abgelehnt → kein automatischer Neuversuch (NAS sperrt Konten sonst nach x Fehlversuchen).
    private var authFailed: Set<UUID> = []
    private var strikes: [UUID: (count: Int, since: Date)] = [:]
    private var retryAt: [UUID: (date: Date, delay: TimeInterval)] = [:]
    private var failCount: [UUID: Int] = [:]
    /// Quiet retries used up since the last wake-up or network change (see quietRetry).
    private var quietRetries: [UUID: Int] = [:]
    private var notified: Set<UUID> = []
    private var hostCache: [String: (date: Date, ok: Bool)] = [:]
    /// IPv4 gateways of the current network path and the router MACs found for them
    /// (nil = not determined yet or no router found). Only looked up when a share has networks set.
    private var gateways: [String] = []
    @Published private(set) var currentRouters: Set<String>?
    private var routersChecked = Date.distantPast
    /// Wake on LAN per server: running wake-up (shared by all shares on that server) and when the last packet went out.
    private var waking: [String: Task<Bool, Never>] = [:]
    private var lastWake: [String: Date] = [:]
    /// How long to wait for a woken server, and how long before the next packet to the same server.
    static let wakeTimeout: TimeInterval = 60
    static let wakeInterval: TimeInterval = 300
    /// Nach Aufwachen/Netzwechsel stehen Server ein paar Sekunden lang nicht zur Verfügung.
    /// In dieser Zeit wird nichts gelöst – bis 1.7 riss genau das nach jedem Aufwachen alle Mounts ab.
    private var settleUntil = Date.distantPast
    private var pending: Task<Void, Never>?
    private var timer: Timer?
    private var configTimer: Timer?
    private var configStamp: Date?
    private var lastMigration = Date()
    private let pathMonitor = NWPathMonitor()
    private var lastPath: String?
    private var lastIfaces: String?
    /// Beginn des aktuellen Netz-Aussetzers und ob er schon im Protokoll steht.
    private var offlineSince: Date?
    private var offlineLogged = false
    /// So lange darf das Netz weg sein, bevor „Warte auf WLAN/LAN“ ins Protokoll kommt.
    static let offlineLogDelay: TimeInterval = 30
    private var subs: Set<AnyCancellable> = []

    #if SNAPSHOT
    /// Nur für tools/snapshot.swift: Beispiel-Freigaben zeigen, nichts prüfen, keine echten Mounts anzeigen.
    private(set) var frozen = false
    func preview(_ items: [(share: Share, status: ShareStatus, usage: Usage?, since: Date?)], checked: Date = Date(),
                 inUse: Set<UUID> = [], listUnreadable: Bool = false) {
        frozen = true
        self.inUse = inUse
        self.listUnreadable = listUnreadable
        pending?.cancel()
        networkReady = true
        shares = items.map(\.share)
        for i in items {
            status[i.share.id] = i.status
            usage[i.share.id] = i.usage
            connectedSince[i.share.id] = i.since
            credentialState[i.share.id] = .system
        }
        lastCheck = checked
    }
    #else
    private let frozen = false
    #endif

    init() {
        Log.rotate()
        Store.migrateIfNeeded()
        let start = Store.startState()
        shares = start.shares
        configStamp = start.stamp
        Log.write(L("Start v\(AppInfo.version): \(shares.count) Freigabe(n)", "Launch v\(AppInfo.version): \(shares.count) share(s)"))
        refreshCredentials()

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                Log.write(L("Aufgewacht", "Woke from sleep"))
                self.settle(25)
                self.retryAt.removeAll()
                self.currentRouters = nil
                self.lastWake.removeAll()
                self.schedule(after: 5)
            }
        }
        // Zurück aus dem Hintergrund (Benutzerwechsel): Anzeige gleich auffrischen.
        Session.start { [weak self] in
            guard let self, !self.frozen else { return }
            self.refreshCredentials()
            self.schedule(after: 1)
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            // Nur echte Wechsel zählen (Schnittstelle, Gateway, online/offline) –
            // macOS meldet sonst auch Kleinkram und beim Start gleich mehrfach.
            var seen = Set<String>()
            let ifaces = path.availableInterfaces.map(\.name).filter { seen.insert($0).inserted }.joined(separator: ", ")
            let gwList = Engine.ipv4Gateways(path)
            let gws = path.gateways.map { "\($0)" }.sorted().joined(separator: ",")
            let sig = "\(path.status)|\(ifaces)|\(gws)"
            let ready = path.status == .satisfied
                && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in
                guard let self, !self.frozen, sig != self.lastPath else { return }
                let first = self.lastPath == nil
                let sameIfaces = self.lastIfaces == ifaces
                self.lastPath = sig
                self.lastIfaces = ifaces
                self.hostCache.removeAll()
                self.gateways = gwList
                self.currentRouters = nil          // new network: look up the router again
                self.lastWake.removeAll()
                let wasReady = self.networkReady
                self.networkReady = ready
                if ready && !wasReady {
                    if first {
                        Log.write(L("Netzwerk bereit (\(ifaces))", "Network ready (\(ifaces))"))
                    } else if let since = self.offlineSince, !self.offlineLogged {
                        // Kurze Aussetzer (Router/DHCP) als eine Zeile statt „Warte …“ + „wieder da“.
                        let secs = max(1, Int(Date().timeIntervalSince(since).rounded()))
                        Log.write(L("Netz kurz weg (\(secs) s), wieder da (\(ifaces))", "Network briefly gone (\(secs) s), back (\(ifaces))"))
                    } else {
                        Log.write(L("Netzwerk wieder da (\(ifaces))", "Network back (\(ifaces))"))
                    }
                    self.offlineSince = nil
                    self.offlineLogged = false
                    if !first { self.settle(15) }
                    self.retryAt.removeAll()
                    self.schedule(after: 2)      // DHCP/DNS kurz setzen lassen
                    return
                }
                if !ready {
                    if first {
                        Log.write(L("Warte auf WLAN/LAN …", "Waiting for Wi-Fi or Ethernet…"))
                        self.offlineLogged = true
                    } else if wasReady {
                        // Erst ins Protokoll, wenn das Netz länger als ein kurzer Aussetzer weg ist.
                        let since = Date()
                        self.offlineSince = since
                        self.offlineLogged = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + Self.offlineLogDelay) { [weak self] in
                            guard let self, !self.networkReady, self.offlineSince == since, !self.offlineLogged else { return }
                            self.offlineLogged = true
                            Log.write(L("Warte auf WLAN/LAN …", "Waiting for Wi-Fi or Ethernet…"))
                        }
                    }
                    self.markWaitingForNetwork()
                    return
                }
                if first { return }
                // Nur das Gateway hat sich geändert (z. B. IPv4-Router kurz weg, IPv6 bleibt): nicht protokollieren.
                if !sameIfaces {
                    Log.write(L("Netzwerk gewechselt (online über \(ifaces))", "Network changed (online via \(ifaces))"))
                }
                self.settle(15)
                self.retryAt.removeAll()
                self.schedule(after: 3)
            }
        }
        pathMonitor.start(queue: .global())

        Prefs.shared.$interval.removeDuplicates().sink { [weak self] secs in
            Task { @MainActor in self?.startTimer(secs) }
        }.store(in: &subs)
        // Änderungen vom anderen Mac (über iCloud Drive) alle 10 s aufgreifen (nur Änderungsdatum, billig).
        configTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reloadConfigIfChanged() }
        }
        // Kein Sofort-Versuch: der erste Durchlauf kommt, sobald der Netzwerk-Monitor „bereit“ meldet.
        // Sicherheitsnetz, falls der Monitor nie meldet: nach 45 s trotzdem prüfen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
            guard let self, !self.networkReady, self.lastPath == nil else { return }
            Log.write(L("Netzwerk-Monitor ohne Meldung, prüfe trotzdem", "No word from the network monitor, checking anyway"))
            self.networkReady = true
            self.schedule(after: 0)
        }
    }

    private func startTimer(_ secs: Double) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: max(15, secs), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.schedule(after: 0) }
        }
        timer?.tolerance = 5
    }

    private func settle(_ seconds: TimeInterval) {
        settleUntil = max(settleUntil, Date().addingTimeInterval(seconds))
        strikes.removeAll()
        quietRetries.removeAll()
        hostCache.removeAll()
    }

    private var settling: Bool { Date() < settleUntil }

    private func reloadConfigIfChanged() {
        if frozen { return }
        // Alte Speicherorte höchstens stündlich prüfen (Dateisystem-Zugriffe auf iCloud Drive), beim Start sofort (init)
        if Date().timeIntervalSince(lastMigration) > 3600 {
            Store.migrateIfNeeded()
            lastMigration = Date()
        }
        // Half-written or not yet downloaded by iCloud Drive: keep the old stamp and try again next time
        guard let (new, stamp) = Store.loadIfChanged(since: configStamp) else {
            // By date only: reading a second time could succeed now and hide that the list in memory is the old one
            let unread = Store.hasUnreadChanges(since: configStamp)
            if unread != listUnreadable {
                listUnreadable = unread
                if unread { Log.write(L("shares.json ist nicht lesbar, Liste bleibt unverändert", "shares.json cannot be read, keeping the list as it is"), problem: true) }
            }
            return
        }
        configStamp = stamp
        listUnreadable = false
        guard new != shares else { return }
        let gone = Set(shares.map(\.id)).subtracting(new.map(\.id))
        for id in gone { forget(id) }
        shares = new
        refreshCredentials()
        Log.write(L("Einstellungen von anderem Mac übernommen: \(new.count) Freigabe(n)", "Settings taken over from another Mac: \(new.count) share(s)"))
        schedule(after: 1)
    }

    /// Before every change to the list: take over what is in the file but not in memory yet. false = the file
    /// cannot be read; the change must not happen then (see `listUnreadable`).
    private func prepareEdit() -> Bool {
        reloadConfigIfChanged()
        return !listUnreadable
    }

    private func persist() {
        if !Store.save(shares) {
            Notifier.send("store.failed", title: L("ShareMount: Einstellungen nicht gespeichert", "ShareMount: settings not saved"),
                          body: L("Die Datei shares.json konnte nicht geschrieben werden. Details im Protokoll.",
                                  "Could not write shares.json. See the log for details."), force: true)
        }
        configStamp = Store.modificationDate()
    }

    /// Ohne Netz warten alle nicht verbundenen Freigaben, außer manuell getrennte und ausgeschaltete:
    /// die sollen nach dem Netz-Comeback nicht plötzlich wieder verbinden oder „Warte auf WLAN“ anzeigen.
    private func markWaitingForNetwork() {
        for s in shares {
            let st = status[s.id]
            guard !(st?.isMounted ?? false), st != .disconnected, st != .disabled, st != .away else { continue }
            status[s.id] = .waitingForNetwork
        }
    }

    private func forget(_ id: UUID) {
        status[id] = nil; usage[id] = nil; connectedSince[id] = nil; events[id] = nil
        strikes[id] = nil; retryAt[id] = nil; failCount[id] = nil; quietRetries[id] = nil; blockedPaths[id] = nil; misplaced[id] = nil
        credentialState[id] = nil
        authFailed.remove(id); manuallyDisconnected.remove(id); notified.remove(id); inUse.remove(id)
    }

    // MARK: Zusammenfassung

    var hasProblem: Bool { shares.contains { status[$0.id]?.isProblem ?? false } }

    var connectedCount: Int { shares.filter { status[$0.id]?.isMounted ?? false }.count }

    var summary: String {
        if shares.isEmpty { return L("Keine Freigaben eingerichtet", "No shares set up") }
        let problems = shares.filter { status[$0.id]?.isProblem ?? false }
        if problems.count == 1 { return L("Problem: \(problems[0].displayName)", "Problem: \(problems[0].displayName)") }
        if problems.count > 1 { return L("Probleme bei \(problems.count) Freigaben", "Problems with \(problems.count) shares") }
        if !networkReady { return L("Warte auf WLAN/LAN …", "Waiting for Wi-Fi or Ethernet…") }
        let n = connectedCount
        let active = shares.filter { $0.enabled && status[$0.id] != .away }.count
        if n == shares.count { return n == 1 ? L("Verbunden", "Connected") : L("Alle \(n) verbunden", "All \(n) connected") }
        if n == active && n > 0 { return L("\(n) verbunden", "\(n) connected") }
        return L("\(n) von \(shares.count) verbunden", "\(n) of \(shares.count) connected")
    }

    // MARK: Verlauf

    private func record(_ s: Share, _ text: String, problem: Bool = false) {
        Log.write("\(s.displayName): \(text)", problem: problem)
        var list = events[s.id] ?? []
        list.insert(ShareEvent(date: Date(), text: text, problem: problem), at: 0)
        events[s.id] = Array(list.prefix(15))
    }

    private func setMounted(_ s: Share, _ path: String) {
        if !(status[s.id]?.isMounted ?? false) || connectedSince[s.id] == nil { connectedSince[s.id] = Date() }
        status[s.id] = .mounted(path)
        retryAt[s.id] = nil
        failCount[s.id] = 0
        quietRetries[s.id] = nil
        strikes[s.id] = nil
        authFailed.remove(s.id)
        if notified.remove(s.id) != nil {
            Notifier.clear(s.id.uuidString)
            if Prefs.shared.notifyRecovery {
                Notifier.send(s.id.uuidString + ".ok", title: L("„\(s.displayName)“ wieder verbunden", "“\(s.displayName)” reconnected"), body: s.address)
            }
        }
    }

    private func setNotMounted(_ s: Share, _ st: ShareStatus) {
        status[s.id] = st
        usage[s.id] = nil
        connectedSince[s.id] = nil
        inUse.remove(s.id)
    }

    private func problemNotice(_ s: Share, _ body: String) {
        guard !settling, networkReady else { return }
        notified.insert(s.id)
        Notifier.send(s.id.uuidString, title: L("ShareMount: „\(s.displayName)“", "ShareMount: “\(s.displayName)”"), body: body)
    }

    // MARK: Prüfen

    /// Entprellt: mehrere Auslöser kurz hintereinander → ein Durchlauf.
    func schedule(after seconds: Double) {
        pending?.cancel()
        pending = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await checkAll()
        }
    }

    private func recheck(_ s: Share, after seconds: Double) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            await check(s)
        }
    }

    /// Mehrere Freigaben auf demselben Server teilen sich eine Erreichbarkeits-Prüfung (5 s gültig).
    private func hostReachable(_ host: String) async -> Bool {
        let key = host.lowercased()
        if let c = hostCache[key], Date().timeIntervalSince(c.date) < 5 { return c.ok }
        let ok = await Mounter.reachable(host)
        hostCache[key] = (Date(), ok)
        return ok
    }

    func checkAll(force: Bool = false) async {
        if frozen { return }
        guard networkReady else {
            markWaitingForNetwork()
            return
        }
        isChecking = true
        await refreshRouters()
        await withTaskGroup(of: Void.self) { group in
            for s in shares { group.addTask { await self.check(s, force: force) } }
        }
        isChecking = false
        lastCheck = Date()
    }

    /// `explicit`: a click on the share, connect even when not on one of its networks or with auto-connect off.
    private func check(_ s: Share, force: Bool = false, explicit: Bool = false) async {
        if frozen { return }
        guard !busy.contains(s.id) else { return }
        busy.insert(s.id)
        defer { busy.remove(s.id) }
        // Freigabe inzwischen entfernt oder geändert (anderer Mac, Einstellungen)?
        guard let s = shares.first(where: { $0.id == s.id }) else { return }

        // 1. Schon gemountet? Dann schauen, ob er noch lebt.
        //    Server (TCP 445) UND Mount (Verzeichnis lesen) werden geprüft. Antwortet nur der Server nicht,
        //    der Mount aber schon, kann das auch an der Prüfung selbst liegen (Lokales-Netzwerk-Recht,
        //    VPN) – dann wird erst nach 3 Fehlschlägen über ≥ 90 s gelöst, sonst nach 2 über ≥ 20 s.
        //    Nie direkt nach Aufwachen/Netzwechsel und nie bei „Automatik aus“.
        if let m = Mounter.find(s) {
            let reachable = await hostReachable(s.host)
            let probe = await Mounter.check(m.path)
            if reachable, let u = probe.usage {
                usage[s.id] = u
                setMounted(s, m.path)
                noteBlockedPath(s, m.path)
                return
            }
            if !networkReady { return }                       // Netz-zurück plant ohnehin neu
            if settling || probe == .stillHanging {
                recheck(s, after: 10)
                return
            }
            if !s.enabled {
                if let u = probe.usage { usage[s.id] = u; setMounted(s, m.path) } else { setNotMounted(s, .disabled) }
                return
            }
            let now = Date()
            let st = strikes[s.id].map { ($0.count + 1, $0.since) } ?? (1, now)
            strikes[s.id] = st
            let cacheOnly = probe.usage != nil                // Server stumm, Mount liest (evtl. nur Cache)
            if !Self.shouldUnmount(strikes: st.0, since: st.1, now: now, cacheOnly: cacheOnly) {
                if let u = probe.usage { usage[s.id] = u; setMounted(s, m.path) } else { status[s.id] = .stale }
                recheck(s, after: cacheOnly ? 35 : 12)        // zeitnah nachprüfen statt erst beim nächsten Durchlauf
                return
            }
            record(s, reachable ? L("Mount reagiert nicht, wird gelöst", "Mount not responding, unmounting")
                                 : L("Server weg, Mount wird gelöst", "Server gone, unmounting"), problem: true)
            if !(await Mounter.unmount(m.path, force: true)) { Log.write("\(s.displayName): " + L("Lösen fehlgeschlagen", "unmount failed"), problem: true) }
            await Mounter.waitUntilFree(m.path)
            strikes[s.id] = nil
            setNotMounted(s, .checking)
            if reachable { problemNotice(s, L("Die Verbindung hing und wurde neu aufgebaut.", "The connection hung and was set up again.")) }
            if !reachable {
                if isAway(s) { setAway(s) } else { setUnreachable(s) }
                return
            }
        }

        // 2. Nicht gemountet – sollen wir?
        if !Self.mayConnect(enabled: s.enabled, explicit: explicit) { setNotMounted(s, .disabled); return }
        if manuallyDisconnected.contains(s.id) && !force { setNotMounted(s, .disconnected); return }
        if authFailed.contains(s.id) && !force { setNotMounted(s, .authFailed); return }
        // Not on one of the share's networks: wait quietly (a click on the share still tries).
        if !s.networks.isEmpty, currentRouters?.isEmpty ?? true { await refreshRouters() }
        if !explicit, isAway(s) { setAway(s); return }
        if status[s.id] == .away, !isAway(s) { record(s, L("wieder in einem erlaubten Netz", "back on an allowed network")) }
        if !force, let r = retryAt[s.id], r.date > Date() { return }

        var reachable = await hostReachable(s.host)
        if !reachable, let mac = wakeMAC(for: s.host), mayWake(s) {
            reachable = await wake(s, mac: mac, force: force)
        }
        guard reachable else {
            setUnreachable(s)
            return
        }
        if status[s.id] == .unreachable { record(s, L("Server wieder erreichbar", "Server reachable again")) }

        // 3. Einbinden – pro Server nacheinander. Mehrere gleichzeitige Mounts auf dieselbe NAS
        //    ließen NetAuth hängen und erzeugten Doppel-Mounts („Name-1“).
        status[s.id] = .mounting
        await lockHost(s.host)
        defer { unlockHost(s.host) }
        if let m = Mounter.find(s) {       // inzwischen anderweitig verbunden (Finder, 2. Durchlauf)
            if let u = await Mounter.probe(m.path) { usage[s.id] = u; setMounted(s, m.path) }
            else { status[s.id] = .stale }
            return
        }
        if !Mounter.isForeignMountPoint(s.cleanMountPath) {
            await Mounter.waitUntilFree(s.cleanMountPath, timeout: 3)
            Mounter.clearLeftover(s.cleanMountPath)
        }
        let (result, pw) = await mountWithStoredCredentials(s)
        switch result {
        case .success(var path):
            // Während des Mounts „Trennen“ geklickt → gleich wieder lösen.
            if manuallyDisconnected.contains(s.id) && !force {
                _ = await Mounter.unmount(path, force: false)
                setNotMounted(s, .disconnected)
                return
            }
            path = await fixFreshMountPath(s, path)
            inUse.remove(s.id)
            record(s, L("verbunden → \(path)", "connected → \(path)"))
            usage[s.id] = await Mounter.probe(path)
            setMounted(s, path)
            noteBlockedPath(s, path)
        case .failure(let err) where err.isAuth && !s.guest:
            authFailed.insert(s.id)
            retryAt[s.id] = nil
            record(s, pw ? L("Anmeldung abgelehnt, keine automatischen Versuche mehr bis zur neuen Anmeldung",
                           "Login rejected, no more automatic attempts until you sign in again")
                         : L("Anmeldung abgelehnt, kein Passwort im Schlüsselbund", "Login rejected, no password in the keychain"), problem: true)
            setNotMounted(s, .authFailed)
            problemNotice(s, pw ? L("Der Server hat Benutzer oder Passwort abgelehnt. Im Menü „Anmelden …“ wählen.",
                                  "The server rejected the user name or password. Choose “Sign In…” in the menu.")
                                : L("Kein Passwort im Schlüsselbund. Im Menü „Anmelden …“ wählen.",
                                    "No password in the keychain. Choose “Sign In…” in the menu."))
        case .failure(let err) where Self.quietRetry(now: Date(), settleUntil: settleUntil, used: quietRetries[s.id] ?? 0):
            // Right after a wake-up or network change the server is often not ready yet: try again shortly,
            // without a problem mark, a notification or a longer wait.
            quietRetries[s.id, default: 0] += 1
            let text = s.guest && err.isAuth ? Self.guestRejectedText : err.text
            record(s, L("\(text) direkt nach Netzwechsel, neuer Versuch in \(Int(Self.quietRetryDelay)) s",
                        "\(text) right after a network change, trying again in \(Int(Self.quietRetryDelay)) s"))
            setNotMounted(s, .checking)
            retryAt[s.id] = nil
            recheck(s, after: Self.quietRetryDelay)
        case .failure(let err):
            let text = s.guest && err.isAuth ? Self.guestRejectedText : err.text
            let delay = Self.nextRetryDelay(after: retryAt[s.id]?.delay)
            retryAt[s.id] = (Date().addingTimeInterval(delay), delay)
            let n = (failCount[s.id] ?? 0) + 1
            failCount[s.id] = n
            record(s, "\(text), " + L("nächster Versuch in \(Self.duration(delay))", "next attempt in \(Self.duration(delay))"), problem: true)
            setNotMounted(s, .failed(text))
            if n == 3 { problemNotice(s, L("Verbinden klappt nicht: \(text). ShareMount versucht es weiter.", "Can’t connect: \(text). ShareMount keeps trying.")) }
        }
    }

    private func lockHost(_ host: String) async {
        let key = Share.normalizeHost(host).lowercased()
        while mountingHosts.contains(key) { try? await Task.sleep(nanoseconds: 300_000_000) }
        mountingHosts.insert(key)
    }

    private func unlockHost(_ host: String) {
        mountingHosts.remove(Share.normalizeHost(host).lowercased())
    }

    // MARK: Networks and Wake on LAN

    /// Looks up the router of the current network, only if a share has networks set; at most once a minute
    /// unless the network changed (then currentRouters is nil).
    private func refreshRouters() async {
        guard shares.contains(where: { !$0.networks.isEmpty || $0.wakeMAC != nil }) else { return }
        if currentRouters != nil, Date().timeIntervalSince(routersChecked) < 60 { return }
        let found = await NetworkIdentity.routers(gateways: currentGateways())
        // An empty result (router not in the table yet, e.g. right after wake) is not kept for a minute:
        // the next check asks again instead of leaving home-only shares "away".
        routersChecked = found.isEmpty ? .distantPast : Date()
        if found != currentRouters ?? [] {
            Log.write(found.isEmpty ? L("Kein Router erkannt (Netz-Regeln: unterwegs)", "No router found (network rules: away)")
                                    : L("Router im Netz: \(found.sorted().joined(separator: ", "))", "Router on this network: \(found.sorted().joined(separator: ", "))"))
        }
        currentRouters = found
    }

    /// Router MACs of the current network for the editor ("Add Current Network").
    func detectCurrentRouters() async -> Set<String> {
        let found = await NetworkIdentity.routers(gateways: currentGateways())
        currentRouters = found
        routersChecked = found.isEmpty ? .distantPast : Date()
        return found
    }

    /// IPv4 gateways of the live network path (after wake the path may not have reported a change),
    /// falling back to the last ones reported.
    private func currentGateways() -> [String] {
        let live = Self.ipv4Gateways(pathMonitor.currentPath)
        return live.isEmpty ? gateways : live
    }

    nonisolated static func ipv4Gateways(_ path: NWPath) -> [String] {
        path.gateways.compactMap { ep -> String? in
            if case .hostPort(let host, _) = ep, case .ipv4(let a) = host { return "\(a)" }
            return nil
        }
    }

    private func isAway(_ s: Share) -> Bool {
        !NetworkIdentity.allows(s.networks, current: currentRouters)
    }

    private func setAway(_ s: Share) {
        if status[s.id] != .away { record(s, L("unterwegs (nicht in einem der Netze), pausiert", "away (not on one of its networks), paused")) }
        setNotMounted(s, .away)
        retryAt[s.id] = nil
    }

    /// Wake on LAN belongs to the server: after saving a share, all shares on its server get the same MAC.
    /// Only a deliberate change spreads (edited share existed and its MAC changed, or a new share brings one);
    /// a new share without a MAC takes the server's, so an empty field never wipes the MAC of the others.
    /// `previous`: nil = new share, .some(mac) = its MAC before the edit.
    static func syncWakeMAC(_ list: [Share], edited id: UUID, previous: String??) -> [Share] {
        var list = list
        guard let i = list.firstIndex(where: { $0.id == id }) else { return list }
        let key = Share.normalizeHost(list[i].host).lowercased()
        let mac = list[i].wakeMAC.flatMap(NetworkIdentity.normalizeMAC)
        list[i].wakeMAC = mac
        let changed: Bool
        switch previous {
        case .none: changed = mac != nil
        case .some(let old): changed = mac != old
        }
        let sameServer = list.indices.filter { $0 != i && Share.normalizeHost(list[$0].host).lowercased() == key }
        if changed {
            for j in sameServer { list[j].wakeMAC = mac }
        } else if mac == nil, let server = wakeMAC(for: list[i].host, in: sameServer.map { list[$0] }) {
            list[i].wakeMAC = server
        }
        return list
    }

    /// Only wake a server on one of the share's own networks, never with a broadcast into a café or hotel network.
    private func mayWake(_ s: Share) -> Bool { Self.mayWake(networks: s.networks, current: currentRouters) }

    /// Wake on LAN needs a network rule: without networks set no packet goes out, with networks only on one of them.
    static func mayWake(networks: [KnownNetwork], current: Set<String>?) -> Bool {
        !networks.isEmpty && NetworkIdentity.allows(networks, current: current)
    }

    /// Wake-on-LAN MAC for a server: set on any share of that server.
    func wakeMAC(for host: String) -> String? { Self.wakeMAC(for: host, in: shares) }

    static func wakeMAC(for host: String, in shares: [Share]) -> String? {
        let key = Share.normalizeHost(host).lowercased()
        return shares.lazy.filter { Share.normalizeHost($0.host).lowercased() == key }
            .compactMap { $0.wakeMAC.flatMap(NetworkIdentity.normalizeMAC) }.first
    }

    /// Sends a magic packet and waits up to wakeTimeout for port 445. All shares of a server share one wake-up;
    /// after a failed one the next packet goes out wakeInterval later (or right away on a click).
    private func wake(_ s: Share, mac: String, force: Bool) async -> Bool {
        let key = Share.normalizeHost(s.host).lowercased()
        if let running = waking[key] {
            status[s.id] = .waking
            return await running.value
        }
        if !force, let last = lastWake[key], Date().timeIntervalSince(last) < Self.wakeInterval { return false }
        lastWake[key] = Date()
        let host = s.host
        let sent = WakeOnLAN.send(mac: mac)
        Log.write("\(host): " + (sent ? L("antwortet nicht, Wake on LAN an \(mac) gesendet", "not answering, Wake on LAN sent to \(mac)")
                                       : L("Wake on LAN an \(mac) konnte nicht gesendet werden", "could not send Wake on LAN to \(mac)")),
                  problem: !sent)
        guard sent else { return false }
        status[s.id] = .waking
        let started = Date()
        let task = Task<Bool, Never> {
            let start = Date()
            while Date().timeIntervalSince(start) < Self.wakeTimeout {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if await Mounter.reachable(host, timeout: 2) { return true }
            }
            return false
        }
        waking[key] = task
        let ok = await task.value
        waking[key] = nil
        hostCache[host.lowercased()] = (Date(), ok)
        let secs = Int(Date().timeIntervalSince(started).rounded())
        Log.write("\(host): " + (ok ? L("aufgewacht nach \(secs) s", "awake after \(secs) s")
                                     : L("nach \(Int(Self.wakeTimeout)) s noch nicht wach", "still not awake after \(Int(Self.wakeTimeout)) s")),
                  problem: !ok)
        return ok
    }

    /// Nur beim Wechsel protokollieren, nicht bei jeder Prüfung erneut.
    private func setUnreachable(_ s: Share) {
        // After a failed wake-up the log already says so; no second "not reachable" line every 5 minutes.
        if status[s.id] != .unreachable, status[s.id] != .waking { record(s, L("Server \(s.host) nicht erreichbar", "Server \(s.host) not reachable")) }
        setNotMounted(s, .unreachable)
    }

    /// Frischer Mount landete auf „Name-1“, obwohl „Name“ inzwischen frei ist (alter Mount war noch nicht ganz weg)?
    /// Direkt nach dem eigenen Mount hat noch niemand etwas geöffnet → sofort sauber neu einbinden.
    /// Skripte und Backups, die mit /Volumes/Name arbeiten, finden die Freigabe sonst nicht.
    private func fixFreshMountPath(_ s: Share, _ path: String) async -> String {
        let clean = s.cleanMountPath
        guard path != clean else { return path }
        if Mounter.isForeignMountPoint(clean) {
            Log.write("\(s.displayName): " + L("\(clean) gehört einem anderen Benutzer dieses Macs, daher \(path)",
                                                      "\(clean) belongs to another user on this Mac, so \(path)"))
            return path
        }
        await Mounter.waitUntilFree(clean, timeout: 4)
        guard !Mounter.isMountPoint(clean), Mounter.clearLeftover(clean) else { return path }
        guard await Mounter.unmount(path, force: false) else { return path }
        await Mounter.waitUntilFree(path)
        if case .success(let p) = await mountWithStoredCredentials(s).0 {
            Log.write("\(s.displayName): " + L("Pfad korrigiert \(path) → \(p)", "path fixed \(path) → \(p)"))
            return p
        }
        return Mounter.find(s)?.path ?? path
    }

    /// Bestehender Mount auf „Name-1“ (z. B. von 1.7 oder vom Finder) – nur auf ausdrücklichen Klick neu einbinden,
    /// denn offene Dokumente (Vorschau, Office) verlören dabei ihren Pfad.
    func fixMountPath(_ s: Share) {
        guard let m = Mounter.find(s), m.path != s.cleanMountPath, !busy.contains(s.id) else { return }
        busy.insert(s.id)
        Task {
            defer { busy.remove(s.id) }
            await lockHost(s.host)
            defer { unlockHost(s.host) }
            guard await Mounter.unmount(m.path, force: false) else {
                record(s, L("Pfad-Korrektur: Freigabe ist in Benutzung, erst Dateien schließen", "Fix path: share is in use, close files first"), problem: true)
                return
            }
            inUse.remove(s.id)
            await Mounter.waitUntilFree(m.path)
            _ = Mounter.clearLeftover(s.cleanMountPath)
            switch await mountWithStoredCredentials(s).0 {
            case .success(let p):
                record(s, L("Pfad korrigiert: \(m.path) → \(p)", "Path fixed: \(m.path) → \(p)"))
                usage[s.id] = await Mounter.probe(p)
                setMounted(s, p)
                noteBlockedPath(s, p)
            case .failure(let e):
                record(s, L("Pfad-Korrektur", "Fix path") + ": \(e.text)", problem: true)
                setNotMounted(s, .checking)
                recheck(s, after: 2)
            }
        }
    }

    private func noteBlockedPath(_ s: Share, _ path: String) {
        let clean = s.cleanMountPath
        let v = Self.pathVerdict(path: path, clean: clean, cleanExists: FileManager.default.fileExists(atPath: clean),
                                 cleanIsMountPoint: Mounter.isMountPoint(clean), cleanIsForeign: Mounter.isForeignMountPoint(clean))
        misplaced[s.id] = v.misplaced
        if v.blocked, blockedPaths[s.id] != clean {
            Log.write("\(s.displayName): " + L("\(clean) ist ein verwaister Ordner (nur mit sudo rmdir zu entfernen)",
                                                      "\(clean) is an orphaned folder (can only be removed with sudo rmdir)"))
        }
        blockedPaths[s.id] = v.blocked ? clean : nil
    }

    // MARK: Reine Entscheidungen (Selbsttests)

    /// Hängender Mount: Server UND Mount tot → nach 2 Fehlschlägen über mindestens 20 s lösen. Antwortet nur der
    /// Server nicht, der Mount liest aber (evtl. nur Cache), kann das an der Prüfung selbst liegen (Lokales-Netzwerk-
    /// Recht, VPN) → erst nach 3 Fehlschlägen über mindestens 90 s.
    static func shouldUnmount(strikes: Int, since: Date, now: Date, cacheOnly: Bool) -> Bool {
        let (need, span): (Int, TimeInterval) = cacheOnly ? (3, 90) : (2, 20)
        return strikes >= need && now.timeIntervalSince(since) >= span
    }

    /// A mount that fails while the network is still settling after a wake-up or network change (or shortly
    /// after) is retried quietly: at most `quietRetryLimit` times, `quietRetryDelay` apart, without a problem mark.
    static let quietRetryDelay: TimeInterval = 10
    static let quietRetryLimit = 2
    static let quietRetryGrace: TimeInterval = 15
    static func quietRetry(now: Date, settleUntil: Date, used: Int) -> Bool {
        used < quietRetryLimit && now < settleUntil.addingTimeInterval(quietRetryGrace)
    }

    static var guestRejectedText: String { L("Server lässt keinen Gastzugang zu", "The server does not allow guest access") }

    /// Wartezeit nach einem fehlgeschlagenen Verbinden verdoppelt sich: 30 s, 1 min, 2 min … höchstens 15 min.
    /// Whether a check may mount the share: auto-connect off only stops the automatic checks,
    /// an explicit click on the share still connects it.
    static func mayConnect(enabled: Bool, explicit: Bool) -> Bool { enabled || explicit }

    static func nextRetryDelay(after previous: TimeInterval?) -> TimeInterval {
        min((previous ?? 15) * 2, 900)
    }

    /// Mount liegt nicht auf dem sauberen Pfad: `misplaced` = „Name“ wäre frei, Hinweis „Pfad korrigieren“ (Pfad des
    /// Mounts); `blocked` = unter „Name“ liegt ein verwaister Ordner, der den sauberen Pfad blockiert.
    /// Gehört „Name“ dem Mount eines anderen Benutzers dieses Macs, ist „Name-1“ richtig: weder noch.
    static func pathVerdict(path: String, clean: String, cleanExists: Bool, cleanIsMountPoint: Bool, cleanIsForeign: Bool)
        -> (misplaced: String?, blocked: Bool) {
        guard path != clean else { return (nil, false) }
        let misplaced = !cleanExists && !cleanIsForeign ? path : nil
        let blocked = cleanExists && !cleanIsMountPoint
        return (misplaced, blocked)
    }

    /// Ohne Passwort: macOS (NetAuth) nimmt das im Schlüsselbund gesicherte Finder-Passwort.
    /// ShareMount liest es nie selbst, also keine Nachfragen nach Updates.
    /// Zweiter Wert: ob überhaupt ein Passwort vorhanden war.
    private func mountWithStoredCredentials(_ s: Share) async -> (Result<String, MountError>, Bool) {
        let system = !s.guest && Keychain.hasSystemPassword(user: s.user, host: s.host)
        return (await Mounter.mount(s, password: nil), system)
    }

    /// Wo liegt das Passwort für diese Freigabe?
    enum Credentials { case system, none, guest }

    /// Nur Metadaten-Abfragen – löst nie eine Schlüsselbund-Nachfrage aus. Ergebnis gecacht für die Oberfläche.
    func refreshCredentials() {
        var map: [UUID: Credentials] = [:]
        for s in shares {
            map[s.id] = s.guest ? .guest : Keychain.hasSystemPassword(user: s.user, host: s.host) ? .system : Credentials.none
        }
        credentialState = map
    }

    func credentials(for s: Share) -> Credentials { credentialState[s.id] ?? .none }

    /// macOS-Anmeldedialog zeigen („Im Schlüsselbund sichern“ anhaken) – danach verbindet ShareMount
    /// für immer ohne eigene Passwörter. Ist die Freigabe verbunden, wird sie dafür kurz getrennt.
    @Published private(set) var signingIn: UUID?
    func signIn(_ s: Share) {
        if s.guest { connect(s); return }      // nothing to sign in with
        guard signingIn == nil else { return }
        signingIn = s.id
        manuallyDisconnected.remove(s.id)
        Task {
            defer { signingIn = nil }
            // Laufende Prüfung abwarten, dann selbst Freigabe und Server sperren (sonst parallele Mounts).
            while busy.contains(s.id) { try? await Task.sleep(nanoseconds: 200_000_000) }
            busy.insert(s.id)
            defer { busy.remove(s.id) }
            await lockHost(s.host)
            defer { unlockHost(s.host) }
            for m in Mounter.current() where s.matches(host: m.host, share: m.share) {
                guard await Mounter.unmount(m.path, force: false) else {
                    record(s, L("Anmelden: Freigabe ist in Benutzung, erst Dateien schließen", "Sign in: share is in use, close files first"), problem: true)
                    return
                }
                await Mounter.waitUntilFree(m.path)
            }
            _ = Mounter.clearLeftover(s.cleanMountPath)
            setNotMounted(s, .mounting)
            NSApp.activate(ignoringOtherApps: true)
            let result = await Mounter.mount(s, password: nil, ui: true)
            refreshCredentials()
            switch result {
            case .success(let path):
                record(s, L("angemeldet → \(path)", "signed in → \(path)"))
                authFailed.remove(s.id)
                usage[s.id] = await Mounter.probe(path)
                setMounted(s, path)
                noteBlockedPath(s, path)
                if credentials(for: s) == .system { Log.write("\(s.displayName): " + L("Passwort liegt im Schlüsselbund von macOS", "password is in the macOS keychain")) }
            case .failure(let e):
                record(s, L("Anmelden", "Sign in") + ": \(e.text)", problem: !e.isCancel)
                if e.isAuth { authFailed.insert(s.id); setNotMounted(s, .authFailed) }
                else { setNotMounted(s, .checking); recheck(s, after: 1) }
            }
        }
    }

    static func duration(_ secs: TimeInterval) -> String {
        secs < 90 ? "\(Int(secs)) s" : "\(Int(secs / 60)) min"
    }

    // MARK: Aktionen aus dem Menü

    func connect(_ s: Share) {
        manuallyDisconnected.remove(s.id)
        authFailed.remove(s.id)
        retryAt[s.id] = nil
        hostCache[s.host.lowercased()] = nil
        Task { await refreshRouters(); await check(s, force: true, explicit: true) }
    }

    /// Files that are open on the share could lose data, so a mount that still works is only forced off with
    /// `force` ("Disconnect Anyway"). If the server is gone it is, there is nothing left to save.
    func disconnect(_ s: Share, force: Bool = false) {
        manuallyDisconnected.insert(s.id)
        inUse.remove(s.id)
        Task {
            var stuck: String?
            for m in Mounter.current() where s.matches(host: m.host, share: m.share) {
                switch await Self.release(force: force, unmount: { await Mounter.unmount(m.path, force: $0) },
                                          mounted: { Mounter.isMountPoint(m.path) },
                                          lost: { if await Mounter.reachable(s.host) { return false }
                                                  return await Mounter.check(m.path).usage == nil }) {
                case .released: break
                case .stuck: stuck = m.path
                case .inUse:
                    record(s, L("Trennen: Freigabe ist in Benutzung, erst Dateien schließen", "Disconnect: share is in use, close files first"), problem: true)
                    manuallyDisconnected.remove(s.id)
                    inUse.insert(s.id)
                    return
                }
            }
            if let stuck {
                // Nicht „getrennt“ anzeigen, solange macOS den Mount noch festhält.
                record(s, L("Trennen fehlgeschlagen, \(stuck) ist noch in Benutzung", "Disconnect failed, \(stuck) is still in use"), problem: true)
                manuallyDisconnected.remove(s.id)
                return
            }
            record(s, L("manuell getrennt", "disconnected manually"))
            setNotMounted(s, .disconnected)
        }
    }

    enum Release { case released, inUse, stuck }

    /// `mounted`: false after a second click or an eject in the Finder, then there is nothing left to do.
    /// `lost`: server gone and the mount does not answer. A slow answer alone (disks spinning up) is not enough.
    static func release(force: Bool, unmount: (_ force: Bool) async -> Bool, mounted: () -> Bool, lost: () async -> Bool) async -> Release {
        if await unmount(false) || !mounted() { return .released }
        if !force { guard await lost() else { return mounted() ? .inUse : .released } }
        return await unmount(true) || !mounted() ? .released : .stuck
    }

    /// Closes the "in use" notice, the share stays connected.
    func keepConnected(_ s: Share) { inUse.remove(s.id) }

    func reconnectAll() {
        manuallyDisconnected.removeAll()
        authFailed.removeAll()
        retryAt.removeAll()
        hostCache.removeAll()
        Task { await checkAll(force: true) }
    }

    func disconnectAll() {
        for s in shares where status[s.id]?.isMounted ?? false { disconnect(s) }
    }

    func open(_ s: Share) {
        if case .mounted(let p) = status[s.id] {
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
        } else {
            connect(s)
        }
    }

    func path(of s: Share) -> String? {
        if case .mounted(let p) = status[s.id] { return p }
        return nil
    }

    // MARK: Einstellungen

    /// `shownWakeMAC`: the MAC the editor showed when it opened (it pre-fills the server's MAC), so that
    /// clearing the field counts as a change. Default: the stored one.
    /// false = not saved because the list cannot be read right now.
    @discardableResult
    func save(_ s: Share, shownWakeMAC: String?? = .none) -> Bool {
        guard prepareEdit() else { return false }
        let stored = shares.first { $0.id == s.id }.map { $0.wakeMAC.flatMap(NetworkIdentity.normalizeMAC) }
        let previousMAC: String?? = stored == nil ? nil : (shownWakeMAC ?? stored)
        var newLogin = false
        if let i = shares.firstIndex(where: { $0.id == s.id }) {
            let old = shares[i]
            newLogin = Self.loginChanged(from: old, to: s)
            shares[i] = s
            // Server oder Freigabe geändert: der alte Mount gehört zu keiner Freigabe mehr → sanft lösen
            // (bleibt er in Benutzung, taucht er unter „Weitere SMB-Freigaben“ auf).
            if !old.matches(host: s.host, share: s.share), let m = Mounter.find(old) {
                status[s.id] = nil; usage[s.id] = nil; connectedSince[s.id] = nil
                misplaced[s.id] = nil; blockedPaths[s.id] = nil; inUse.remove(s.id)
                Task {
                    if await Mounter.unmount(m.path, force: false) {
                        Log.write("\(old.displayName): " + L("alte Adresse getrennt (\(m.path))", "old address disconnected (\(m.path))"))
                    }
                }
            }
        } else {
            shares.append(s)
        }
        shares = Self.syncWakeMAC(shares, edited: s.id, previous: previousMAC)
        persist()
        refreshCredentials()
        authFailed.remove(s.id)
        manuallyDisconnected.remove(s.id)
        retryAt[s.id] = nil
        Task {
            let reconnect = newLogin ? await dropOldLogin(s) : false
            await refreshRouters()
            await check(s, force: true, explicit: reconnect)
        }
        return true
    }

    /// Same share, other user (or guest instead of a user): an existing mount keeps the old login.
    static func loginChanged(from old: Share, to new: Share) -> Bool {
        old.matches(host: new.host, share: new.share)
            && (old.guest != new.guest || (!new.guest && old.user.lowercased() != new.user.lowercased()))
    }

    /// Releases the mount made with the old login so that the check after it connects with the new one. Waits for
    /// a connection attempt that is still running with the old login. true = there was a mount and it is gone.
    private func dropOldLogin(_ s: Share) async -> Bool {
        while busy.contains(s.id) { try? await Task.sleep(nanoseconds: 200_000_000) }
        busy.insert(s.id)
        defer { busy.remove(s.id) }
        await lockHost(s.host)
        defer { unlockHost(s.host) }
        authFailed.remove(s.id)      // the old login's result, if that attempt just failed
        retryAt[s.id] = nil
        guard let m = Mounter.find(s) else { return false }
        if await Mounter.unmount(m.path, force: false) {
            inUse.remove(s.id)
            record(s, L("getrennt, verbindet mit der neuen Anmeldung", "disconnected, connecting with the new login"))
            await Mounter.waitUntilFree(m.path)
            return true
        } else {
            record(s, L("Freigabe ist in Benutzung, die neue Anmeldung gilt ab dem nächsten Verbinden",
                        "Share is in use, the new login applies the next time it connects"), problem: true)
            return false
        }
    }

    func remove(_ s: Share, unmount: Bool) {
        guard prepareEdit() else { return }
        shares.removeAll { $0.id == s.id }
        forget(s.id)
        persist()
        if unmount, let m = Mounter.find(s) {
            Task { _ = await Mounter.unmount(m.path, force: false) }
        }
        Log.write("\(s.displayName): " + L("entfernt", "removed"))
    }

    func move(from source: IndexSet, to destination: Int) {
        let shown = shares
        guard prepareEdit(), shares == shown else { return }     // positions belong to the list as it was shown
        shares.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    /// Keyboard and VoiceOver: one place up (-1) or down (+1).
    func move(_ id: UUID, by offset: Int) {
        guard prepareEdit(), let new = Self.moved(shares, id: id, by: offset) else { return }
        shares = new
        persist()
    }

    /// The list with the share moved by `offset` places, nil if it is already at that end (or unknown).
    static func moved(_ list: [Share], id: UUID, by offset: Int) -> [Share]? {
        guard let i = list.firstIndex(where: { $0.id == id }), list.indices.contains(i + offset), offset != 0 else { return nil }
        var list = list
        list.insert(list.remove(at: i), at: i + offset)
        return list
    }

    /// Eine einzelne fremde Freigabe übernehmen (Menü „Weitere SMB-Freigaben“).
    func adopt(_ m: MountInfo) {
        guard prepareEdit(), !shares.contains(where: { $0.matches(host: m.host, share: m.share) }) else { return }
        shares.append(Share(adopting: m))
        persist()
        refreshCredentials()
        schedule(after: 0)
    }

    /// Übernimmt Freigaben, die gerade (z. B. per Finder) eingebunden sind.
    func importCurrentMounts() -> Int {
        guard prepareEdit() else { return 0 }
        var added = 0
        for m in Mounter.current() where !shares.contains(where: { $0.matches(host: m.host, share: m.share) }) {
            shares.append(Share(adopting: m))
            added += 1
        }
        if added > 0 { persist(); refreshCredentials() }
        schedule(after: 0)
        return added
    }

    /// Eingebundene SMB-Freigaben, die ShareMount (noch) nicht kennt.
    var foreignMounts: [MountInfo] {
        if frozen { return [] }
        return Mounter.current().filter { m in !shares.contains { $0.matches(host: m.host, share: m.share) } }
    }
}

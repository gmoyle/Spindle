import Cocoa

class MainViewController: NSViewController {

    // UI Elements
    // UI Components - internal for extension access
    internal var titleLabel: NSTextField!
    internal var sourceLabel: NSTextField!
    /// A line per disc in a drive, each with its Cancel (`reloadDiscLines`).
    internal var discLinesStack: NSStackView!
    internal var shownDiscLines: [DiscStatusLine] = []
    /// What a disc with no rip under way says ("Ready to rip").
    internal var idleDiscStatus = "Ready to rip"
    internal var sourceDropDown: NSPopUpButton!
    internal var refreshDrivesButton: NSButton!
    internal var browseSourceButton: NSButton!
    internal var ripButton: NSButton!
    internal var progressIndicator: NSProgressIndicator!
    internal var progressStatusLabel: NSTextField!
    internal var totalRipSizeBytes: Int64 = 0
    internal var logTextView: NSTextView!
    internal var activeMediaRipper: MediaRipper?
    internal var scrollView: NSScrollView!

    // Embedded queue table
    internal var queueTableView: NSTableView!
    internal var queueScrollView: NSScrollView!
    internal var queueJobs: [ConversionQueue.ConversionJob] = []
    /// The Discs list: discs in the drives and every rip, each with its Cancel.
    internal var discRows: [DiscListRow] = []
    /// Set by tests in place of Settings ▸ Rips Folder.
    internal var ripsFolderOverride: String?
    /// Where film and TV rips are written before they're routed (Settings ▸ Rips Folder).
    internal var ripsFolder: String { ripsFolderOverride ?? settingsManager.lastOutputPath ?? "" }
    internal var queueEncodePhase = false  // false: reading disc, true: background encode

    // Collapsible log
    internal var logDisclosureButton: NSButton!
    internal var logDisclosureLabel: NSTextField!
    internal var logHeightConstraint: NSLayoutConstraint!

    // Automation Settings
    internal var autoRipCheckbox: NSButton!
    internal var autoEjectCheckbox: NSButton!
    internal var skipRippedCheckbox: NSButton!
    internal var keepAwakeCheckbox: NSButton!
    internal var settingsButton: NSButton!
    internal var reviewRipsButton: NSButton!
    private var routingReviewWindowController: RoutingReviewWindowController?
    /// True while a queue-driven rip (e.g. Blu-ray) is extracting, so the rip
    /// button acts as a Cancel control.
    internal var queueRipInProgress = false
    /// Jobs reading a disc, in the order they started: one per drive. The queue
    /// reads the next disc while earlier jobs encode, so encode events from
    /// other jobs must not reset the rip UI.
    internal var readingJobIds: [UUID] = []
    /// The first job still reading a disc, if any.
    internal var extractingJobId: UUID? { readingJobIds.first }
    /// Each reading job's progress (0…1) and disc size in bytes, when known.
    internal var readProgress: [UUID: Double] = [:]
    internal var readSizes: [UUID: Int64] = [:]
    /// Each disc's lookup, by mount point, so a disc is ripped under its own
    /// title when two drives hold discs.
    internal var discLookups: [String: DiscLookup] = [:]

    // Drive Detection - internal for extension access
    internal var detectedDrives: [OpticalDrive] = []
    /// Discs whose eject macOS refused while the Mac was locked.
    internal let deferredEjects = DeferredEjects()
    /// Unsure film lookups waiting for the user's pick, and their windows.
    internal var titleChoices: [TitleChoice] = []
    internal var titleChooserWindows: [TitleChooserWindowController] = []
    /// Names picked for rips this session ("Se7en (1995) · Disc 2"), by job.
    internal var ripNames: [UUID: String] = [:]
    /// Where a renamed rip's files are now, by job.
    internal var ripFolders: [UUID: String] = [:]
    /// Rips from earlier sessions, from the rip history (`reloadEarlierRips`).
    internal var earlierRips: [RipHistoryEntry] = []
    internal var driveDetector = DriveDetector.shared
    internal var settingsManager = SettingsManager.shared
    internal var resolvedDiscTitle: String? = nil
    /// The looked-up film's library name, with its id ("Title (Year) {imdb-tt…}").
    /// Used only while it still matches `resolvedDiscTitle`.
    internal var resolvedLibraryName: String?
    /// The album for an audio CD in the drive, once MusicBrainz has answered.
    internal var resolvedAlbum: AlbumRelease? = nil
    /// A probe says the disc's label names a TV series (advisory only: the
    /// title durations still decide movie-vs-TV; see probeLikelySeries).
    internal var resolvedLikelySeries: Bool = false
    /// Discs (by mount point) to import as home videos though they're pressed:
    /// detected as home-made, or marked so in the "Which film is this?" window.
    internal var homeVideoMounts: Set<String> = []
    /// Import Media: what's left to import, and the one being read (its mount
    /// point or image path).
    internal var pendingImports: [ImportUnit] = []
    internal var activeImport: String?
    internal var importMediaButton: NSButton!
    /// The device each disc was mounted from, by mount point, kept after an
    /// unmount so a disc remounted under a new name is recognised.
    internal var mountDevices: [String: String] = [:]
    /// Rips cancelled because their disc was renamed and is being ripped again.
    internal var supersededJobs: Set<UUID> = []
    /// Mount points a disc was renamed away from: a lookup that finishes for
    /// one mustn't start a rip there.
    internal var renamedMounts: Set<String> = []

    // DVD Ripper
    internal var dvdRipper: DVDRipper!
    private var currentTitles: [DVDTitle] = []

    // Conversion Queue
    internal let conversionQueue = ConversionQueue()

    // Settings Windows
    private var detailedSettingsWindowController: DetailedSettingsWindowController?

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        setupUI()
        setupDVDRipper()
        setupConversionQueue()
        settingsManager.setDefaultsIfNeeded()  // must run before loadSettings reads values
        loadSettings()
        refreshDrives()
        driveDetector.delegate = self
        driveDetector.startMonitoring()
        observeScreenUnlock()
        
        // Check FFmpeg and hardware acceleration on startup
        checkFFmpegAndHardwareAcceleration()

        // Warn if running from a non-permanent location (DMG, /tmp, Downloads)
        // TCC permission grants won't persist unless the app is in /Applications or ~/Applications
        checkInstallLocation()
    }

    private func checkInstallLocation() {
        let bundlePath = Bundle.main.bundlePath
        let permanent = ["/Applications/", "/Users/\(NSUserName())/Applications/"]
        let isInstalled = permanent.contains { bundlePath.hasPrefix($0) }
        guard !isInstalled else { return }

        // Only show once per app location to avoid nagging
        let key = "installWarningShown_\(bundlePath.hash)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            let alert = NSAlert()
            alert.messageText = "Move Spindle to Applications"
            alert.informativeText = """
                Spindle is running from:
                \(bundlePath)

                For disc access permissions to be remembered by macOS, the app must be in your Applications folder. If you leave it here, macOS may ask for permission every time you rip.

                Drag Spindle to /Applications or ~/Applications to fix this.
                """
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    deinit {
        // Clean up delegate references and monitoring to prevent retain cycles
        driveDetector.delegate = nil
        driveDetector.stopMonitoring()
        dvdRipper?.delegate = nil
        conversionQueue.delegate = nil
        conversionQueue.mainDelegate = nil
        conversionQueue.ejectionDelegate = nil

        // Clean up window controllers
        detailedSettingsWindowController = nil
    }

    private func setupConversionQueue() {
        conversionQueue.ejectionDelegate = self
        conversionQueue.mainDelegate = self
    }

    private func setupUI() {
        setupTitleLabel()
        setupSourceSection()
        setupAutomationSettings()
        setupRipButton()
        setupProgressIndicator()
        setupQueueTable()
        reloadEarlierRips()
        setupLogTextView()
        setupConstraints()
    }

    private func setupTitleLabel() {
        titleLabel = NSTextField(labelWithString: "Spindle")
        titleLabel.font = NSFont.systemFont(ofSize: 24, weight: .bold)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(titleLabel)
    }

    private func setupSourceSection() {
        sourceLabel = NSTextField(labelWithString: "Detected Disc:")
        setupDiscLines()

        sourceDropDown = NSPopUpButton()
        sourceDropDown.translatesAutoresizingMaskIntoConstraints = false
        sourceDropDown.target = self
        sourceDropDown.action = #selector(driveSelectionChanged)
        sourceDropDown.isHidden = true  // Hide by default, show only when needed
        view.addSubview(sourceDropDown)

        refreshDrivesButton = NSButton(title: "Refresh", target: self, action: #selector(refreshDrives))
        refreshDrivesButton.translatesAutoresizingMaskIntoConstraints = false
        refreshDrivesButton.isHidden = false  // Show refresh button for manual refresh
        view.addSubview(refreshDrivesButton)

        browseSourceButton = NSButton(title: "Browse", target: self, action: #selector(browseSourcePath))
        browseSourceButton.translatesAutoresizingMaskIntoConstraints = false
        browseSourceButton.isHidden = true  // Hide by default
        view.addSubview(browseSourceButton)
    }

    private func setupAutomationSettings() {
        autoRipCheckbox = NSButton(
            checkboxWithTitle: "Auto-rip inserted discs",
            target: self,
            action: #selector(autoRipToggled)
        )
        autoRipCheckbox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(autoRipCheckbox)

        autoEjectCheckbox = NSButton(
            checkboxWithTitle: "Auto-eject after ripping",
            target: self,
            action: #selector(autoEjectToggled)
        )
        autoEjectCheckbox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(autoEjectCheckbox)

        skipRippedCheckbox = NSButton(
            checkboxWithTitle: "Skip discs already ripped (hold ⌥ on insert to re-rip)",
            target: self,
            action: #selector(skipRippedToggled)
        )
        skipRippedCheckbox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(skipRippedCheckbox)

        keepAwakeCheckbox = NSButton(
            checkboxWithTitle: "Keep this Mac awake and unlocked while Spindle is open",
            target: self,
            action: #selector(keepAwakeToggled)
        )
        keepAwakeCheckbox.toolTip = "macOS won't mount or eject discs while the Mac is locked. "
            + "With this on, the display stays on and the Mac doesn't lock by itself, so you can "
            + "keep inserting discs without unlocking. Anyone at the Mac can use it meanwhile. "
            + "Locking it yourself still locks it."
        keepAwakeCheckbox.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(keepAwakeCheckbox)

        settingsButton = NSButton(title: "Settings...", target: self, action: #selector(showSettings))
        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(settingsButton)

        // Opens the non-blocking Movie/TV routing review. Title carries a badge
        // count so pending decisions are visible without blocking rips.
        importMediaButton = NSButton(title: "Import Media…", target: self, action: #selector(importMedia))
        importMediaButton.translatesAutoresizingMaskIntoConstraints = false
        importMediaButton.toolTip = "Import copied DVDs and Blu-rays, disc images, photos and other files "
            + "from a drive or folder, as if each were a disc"
        view.addSubview(importMediaButton)

        reviewRipsButton = NSButton(title: "Review Rips", target: self, action: #selector(showRoutingReview))
        reviewRipsButton.translatesAutoresizingMaskIntoConstraints = false
        reviewRipsButton.isHidden = true  // shown only when items are pending
        view.addSubview(reviewRipsButton)

        NotificationCenter.default.addObserver(
            self, selector: #selector(pendingRoutingsChanged),
            name: PendingRoutingQueue.didChangeNotification, object: nil)
        updateReviewRipsButton()
    }

    /// Reflect the pending-routing count in the Review Rips button (shown only
    /// when there's something to review).
    @objc internal func pendingRoutingsChanged() {
        DispatchQueue.main.async { [weak self] in self?.updateReviewRipsButton() }
    }

    private func updateReviewRipsButton() {
        let count = PendingRoutingQueue.shared.count
        reviewRipsButton?.isHidden = count == 0
        reviewRipsButton?.title = count > 0 ? "Review Rips (\(count))" : "Review Rips"
    }

    @objc private func showRoutingReview() {
        if routingReviewWindowController == nil {
            routingReviewWindowController = RoutingReviewWindowController()
        }
        routingReviewWindowController?.showWindow(nil)
        routingReviewWindowController?.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupRipButton() {
        ripButton = NSButton(title: "Start Ripping", target: self, action: #selector(ripButtonPressed))
        ripButton.bezelStyle = .rounded
        ripButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(ripButton)
    }

    @objc private func ripButtonPressed() {
        if queueRipInProgress {
            cancelQueueRip()
        } else if activeMediaRipper != nil {
            cancelRipping()
        } else {
            startRipping()
        }
    }

    /// Cancel a queue-driven rip in progress (Blu-ray and any queued job). Cleanly
    /// terminates the active ripper — no orphaned makemkvcon — and resets the UI.
    @objc private func cancelQueueRip() {
        cancelReading()
    }

    @objc private func cancelRipping() {
        appendToLog("Cancelling rip...")
        setDiscStatus("Cancelling…")
        activeMediaRipper?.cancelRipping()
        activeMediaRipper = nil
        // Clean up any temp VOB files left behind
        let tmp = NSTemporaryDirectory()
        if let files = try? FileManager.default.contentsOfDirectory(atPath: tmp) {
            for file in files where file.hasPrefix("temp_dvd_title_") && file.hasSuffix(".vob") {
                try? FileManager.default.removeItem(atPath: tmp + file)
            }
        }
        resetRipUI()
    }

    internal func resetRipUI() {
        queueRipInProgress = false
        ripButton.title = "Start Ripping"
        ripButton.isEnabled = true
        progressIndicator.doubleValue = 0
        progressIndicator.isHidden = true
        progressStatusLabel.stringValue = ""
        progressStatusLabel.isHidden = true
        updateDriveDropdown()
    }

    private func setupProgressIndicator() {
        progressIndicator = NSProgressIndicator()
        progressIndicator.style = .bar
        progressIndicator.isIndeterminate = false
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 100
        progressIndicator.doubleValue = 0
        progressIndicator.isHidden = true
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progressIndicator)

        progressStatusLabel = NSTextField(labelWithString: "")
        progressStatusLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        progressStatusLabel.textColor = NSColor.secondaryLabelColor
        progressStatusLabel.alignment = .center
        progressStatusLabel.isHidden = true
        progressStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(progressStatusLabel)
    }

    private func setupQueueTable() {
        queueTableView = NSTableView()
        queueTableView.rowHeight = 22
        queueTableView.allowsMultipleSelection = false
        queueTableView.usesAlternatingRowBackgroundColors = true

        let columns: [(id: String, title: String, width: CGFloat)] = [
            ("disc", "Disc", 120),
            ("title", "Ripping As", 200),
            ("status", "Status", 160),
            ("progress", "Progress", 70),
            ("duration", "Time", 60),
            ("cancel", "", 70)
        ]
        for spec in columns {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(spec.id))
            column.title = spec.title
            column.width = spec.width
            queueTableView.addTableColumn(column)
        }

        queueTableView.dataSource = self
        queueTableView.delegate = self
        queueTableView.menu = makeQueueContextMenu()
        queueTableView.target = self
        queueTableView.doubleAction = #selector(queueChooseFilm(_:))

        queueScrollView = NSScrollView()
        queueScrollView.hasVerticalScroller = true
        queueScrollView.documentView = queueTableView
        queueScrollView.borderType = .bezelBorder
        queueScrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(queueScrollView)
    }

    private func setupLogTextView() {
        // Log is shown by default so rip status and errors are visible without the
        // user having to expand a collapsed panel.
        logDisclosureButton = NSButton(title: "Hide Log", target: self, action: #selector(toggleLogVisibility))
        logDisclosureButton.bezelStyle = .disclosure
        logDisclosureButton.setButtonType(.pushOnPushOff)
        logDisclosureButton.state = .on
        logDisclosureButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(logDisclosureButton)

        let disclosureLabel = NSTextField(labelWithString: "Log")
        disclosureLabel.font = NSFont.systemFont(ofSize: 12)
        disclosureLabel.textColor = .secondaryLabelColor
        disclosureLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(disclosureLabel)
        logDisclosureLabel = disclosureLabel

        // A bare NSTextView() has a zero frame and doesn't resize with its scroll
        // view, so its text container stays 0 wide and nothing is ever drawn.
        // scrollableTextView() returns the pair already set up to track the width.
        scrollView = NSTextView.scrollableTextView()
        logTextView = scrollView.documentView as? NSTextView
        logTextView.isEditable = false
        logTextView.isSelectable = true
        logTextView.font = Self.logFont
        logTextView.textColor = .labelColor
        logTextView.drawsBackground = true
        logTextView.backgroundColor = .textBackgroundColor

        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.isHidden = false
        view.addSubview(scrollView)
    }

    @objc private func toggleLogVisibility() {
        let show = logDisclosureButton.state == .on
        scrollView.isHidden = !show
        logHeightConstraint.constant = show ? 180 : 0
        logDisclosureButton.title = show ? "Hide Log" : "Show Log"
    }

    private func setupDVDRipper() {
        dvdRipper = DVDRipper()
        dvdRipper.delegate = self
    }

    @objc private func browseSourcePath() {
        let openPanel = NSOpenPanel()
        openPanel.canChooseFiles = false
        openPanel.canChooseDirectories = true
        openPanel.allowsMultipleSelection = false
        openPanel.title = "Select a Disc or Disc Folder"

        if let url = testingUtils.showFilePanel(
            openPanel, testPath: "/tmp/test_dvd", logHandler: { [weak self] logMessage in
            self?.appendToLog(logMessage)
        }) {
            // Add custom path to dropdown
            sourceDropDown.addItem(withTitle: "Custom: \(url.lastPathComponent)")
            sourceDropDown.selectItem(at: sourceDropDown.numberOfItems - 1)

            // Save the selection
            saveCurrentSettings()
        }
    }

    @objc internal func startRipping() {
        appendToLog("startRipping method called")

        // Block ripping if not installed — TCC grants won't persist from a DMG or Downloads
        let bundlePath = Bundle.main.bundlePath
        let permanent = ["/Applications/", "/Users/\(NSUserName())/Applications/"]
        if !permanent.contains(where: { bundlePath.hasPrefix($0) }) {
            let alert = NSAlert()
            alert.messageText = "Install Required Before Ripping"
            alert.informativeText = "Spindle must be in your Applications folder for disc access permissions to be remembered by macOS. Drag it from the DMG to Applications, then relaunch."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        // Check if we have a detected disc
        // The disc chosen in the Source menu (or the newest), never one that
        // has left the drive.
        let driveCount = detectedDrives.count
        detectedDrives.removeAll { !FileManager.default.fileExists(atPath: $0.mountPoint) }
        if detectedDrives.count != driveCount { updateDriveDropdown() }
        guard let currentDrive = getSelectedDrive() ?? detectedDrives.last else {
            showAlert(title: "No Disc Detected",
                      message: "Insert a DVD, Blu-ray, music CD, photo disc or data disc to start.")
            return
        }

        guard !conversionQueue.hasActiveJob(forSourcePath: currentDrive.mountPoint) else {
            appendToLog("A rip for \(currentDrive.displayName) is already queued or in progress.")
            showAlert(title: "Already Ripping",
                      message: "A rip for this disc is already in progress or queued. Open the Queue window for details.")
            return
        }

        guard !ripsFolder.isEmpty else {
            showAlert(title: "Error", message: "Choose a Rips Folder in Settings.")
            return
        }

        // Check if FFmpeg is available
        installFFmpegIfNeeded()

        // Detect media type
        let mediaRipper = MediaRipper()
        let mediaType = mediaRipper.detectMediaType(path: currentDrive.mountPoint)

        appendToLog("Starting rip of \(currentDrive.displayName)...")
        appendToLog("Source: \(currentDrive.mountPoint)")
        appendToLog("Output: \(ripsFolder)")

        guard mediaType.isImportSupported else {
            showAlert(title: "Error", message: mediaType == .unknown
                ? "No disc Spindle can rip was found. Please ensure the disc is properly inserted."
                : "Spindle can't import \(mediaType.displayName.lowercased())s yet.")
            return
        }

        if mediaType == .photoDisc {
            var proceed = false
            askPhotoDestinationIfNeeded { proceed = $0 }
            guard proceed else { return }
        }

        let configuration = ripConfiguration(for: mediaType, mountPoint: currentDrive.mountPoint)

        saveCurrentSettings()

        let discTitle = queueTitle(for: currentDrive, configuration: configuration)
        appendToLog("Queued: \(discTitle) (\(mediaType.displayName))")

        conversionQueue.addJob(
            sourcePath: currentDrive.mountPoint,
            outputDirectory: configuration.outputDirectory,
            configuration: configuration,
            mediaType: mediaType,
            discTitle: discTitle
        )
    }

    func generateDiscTitle(from sourcePath: String) -> String {
        // If no drives are detected, extract from source path
        if detectedDrives.isEmpty {
            let pathComponent = URL(fileURLWithPath: sourcePath).lastPathComponent
            return pathComponent.isEmpty ? "Unknown Disc" : pathComponent
        }

        // Try to get disc title from selected drive using the utility method
        let selectedIndex = sourceDropDown.indexOfSelectedItem
        if selectedIndex >= 0 && selectedIndex < detectedDrives.count {
            let selectedDrive = detectedDrives[selectedIndex]
            return selectedDrive.displayName
        }

        // Fall back to last path component
        let pathComponent = URL(fileURLWithPath: sourcePath).lastPathComponent
        return pathComponent.isEmpty ? "Unknown Disc" : pathComponent
    }

    // MARK: - Drive Detection and Settings

    @objc private func refreshDrives() {
        appendToLog("Scanning for discs...")
        // Imports aren't in a drive: keep them.
        detectedDrives = driveDetector.detectOpticalDrives()
            + detectedDrives.filter { ImportSources.shared.contains($0.mountPoint) }
        updateDriveDropdown()

        if detectedDrives.isEmpty {
            appendToLog("No discs detected. Insert a DVD, Blu-ray, music CD, photo or data disc.")
        } else {
            appendToLog("Found \(detectedDrives.count) disc(s):")
            for drive in detectedDrives {
                let driveTypeString = drive.type.displayName
                appendToLog("  - \(drive.displayName) (\(driveTypeString))")
            }
        }
    }

    /// Set the disc status line ("<Title> (<Type>) - <status>") shown above the
    /// output field. `status` is the current phase — "Ready to rip", "Ripping…",
    /// "Cancelling…", etc. No-op when no disc is present (the empty-state message
    /// is handled by updateDriveDropdown).
    internal func setDiscStatus(_ status: String) {
        idleDiscStatus = status
        reloadDiscLines()
    }

    func updateDriveDropdown() {
        reloadDiscList()
        // Update the source label to show current disc status
        if detectedDrives.isEmpty {
            resolvedDiscTitle = nil
            resolvedLikelySeries = false
            sourceLabel.stringValue = "No disc detected – insert a DVD, Blu-ray, CD or data disc"
            ripButton.isEnabled = false
        } else {
            setDiscStatus("Ready to rip")
            ripButton.isEnabled = !queueRipInProgress
        }
        
        // The dropdown is now hidden, but we'll keep the logic for advanced users
        let currentSelection = sourceDropDown.titleOfSelectedItem
        let _ = sourceDropDown.indexOfSelectedItem
        
        sourceDropDown.removeAllItems()

        if detectedDrives.isEmpty {
            sourceDropDown.addItem(withTitle: "No drives detected")
            sourceDropDown.isEnabled = false
        } else {
            sourceDropDown.isEnabled = true

            for drive in detectedDrives {
                let driveTypeString = drive.type.displayName
                let title = "\(drive.name) (\(driveTypeString))"
                sourceDropDown.addItem(withTitle: title)
            }

            // Try to restore the previous selection by matching drive names
            var selectionRestored = false
            if let previousSelection = currentSelection, !previousSelection.contains("No drives detected") {
                for (index, drive) in detectedDrives.enumerated() {
                    let driveTypeString = drive.type.displayName
                    let title = "\(drive.name) (\(driveTypeString))"
                    if title == previousSelection || previousSelection.contains(drive.name) {
                        sourceDropDown.selectItem(at: index)
                        selectionRestored = true
                        break
                    }
                }
            }
            
            // If selection wasn't restored, try using saved index
            if !selectionRestored {
                let savedIndex = settingsManager.selectedDriveIndex
                if savedIndex < detectedDrives.count {
                    sourceDropDown.selectItem(at: savedIndex)
                } else if detectedDrives.count == 1 {
                    // Auto-select if only one drive
                    sourceDropDown.selectItem(at: 0)
                    settingsManager.selectedDriveIndex = 0
                }
            }
        }
    }

    @objc private func driveSelectionChanged() {
        saveCurrentSettings()
    }

    // MARK: - Automation Settings Actions

    @objc internal func autoRipToggled() {
        settingsManager.autoRipEnabled = autoRipCheckbox.state == .on
        appendToLog("Auto-rip \(settingsManager.autoRipEnabled ? "enabled" : "disabled")")
    }

    @objc internal func autoEjectToggled() {
        settingsManager.autoEjectEnabled = autoEjectCheckbox.state == .on
        appendToLog("Auto-eject \(settingsManager.autoEjectEnabled ? "enabled" : "disabled")")
    }

    @objc internal func skipRippedToggled() {
        settingsManager.skipRippedDiscs = skipRippedCheckbox.state == .on
        appendToLog("Skip already-ripped discs \(settingsManager.skipRippedDiscs ? "enabled" : "disabled")")
    }

    @objc internal func keepAwakeToggled() {
        settingsManager.keepMacAwake = keepAwakeCheckbox.state == .on
        KeepAwake.shared.setEnabled(settingsManager.keepMacAwake)
        appendToLog(settingsManager.keepMacAwake
            ? "This Mac will stay awake and unlocked while Spindle is open, so discs can be swapped "
              + "without unlocking it."
            : "This Mac can sleep and lock again. Unlock it before inserting a disc.")
    }

    @objc private func showSettings() {
        print("[DEBUG] showSettings called - using DetailedSettingsWindowController")

        // Create or reuse the detailed settings window controller
        if detailedSettingsWindowController == nil {
            detailedSettingsWindowController = DetailedSettingsWindowController()
        }

        // Show the window
        detailedSettingsWindowController?.showWindow(nil)
        print("[DEBUG] Detailed settings window should be visible now")
    }

}

// MARK: - DriveDetectorDelegate

extension MainViewController: DriveDetectorDelegate {
    func driveDetector(_ detector: DriveDetector, didDetectNewDisc drive: OpticalDrive) {
        DispatchQueue.main.async {
            // Not a disc Spindle can read: say so and leave it alone.
            guard drive.type.isImportSupported else {
                self.appendToLog("\(drive.type.displayName) detected: \(drive.name). "
                    + "Spindle can't import it, so it was left in the drive.")
                return
            }
            // The same disc under a new name (macOS renamed it): replace its rip.
            self.supersedeReads(onDevice: drive.devicePath, renamedTo: drive.mountPoint)
            self.mountDevices[drive.mountPoint] = drive.devicePath
            self.renamedMounts.remove(drive.mountPoint)
            self.detectedDrives.append(drive)
            self.appendToLog("New disc detected: \(drive.displayName) (\(drive.type.displayName))")
            self.resolvedDiscTitle = nil
            self.resolvedLibraryName = nil
            self.resolvedAlbum = nil
            self.resolvedLikelySeries = false
            self.rememberLookup(for: drive)
            self.updateDriveDropdown()
            // Auto-rip only after the lookup resolves (or fails) so the rip is
            // named properly from the start: "Movie (Year)", or Artist / Album.
            switch drive.type {
            case .photoDisc:
                self.askPhotoDestinationIfNeeded { proceed in
                    if proceed {
                        self.autoStartRipping(for: drive)
                    } else if !self.finishImport(at: drive.mountPoint) {
                        self.appendToLog("Photo disc left in the drive. Click Start Ripping to import it later.")
                    }
                }
                return
            case .dataDisc:
                self.autoStartRipping(for: drive)
                return
            case .dvd where self.homeVideoInfo(for: .dvd, mountPoint: drive.mountPoint) != nil:
                self.appendToLog("Recordable DVD: importing it as a home video.")
                self.autoStartRipping(for: drive)
                return
            default:
                break
            }
            if drive.type == .audioCD {
                self.lookupAlbum(forCDAt: drive.mountPoint) { album in
                    self.resolvedAlbum = album
                    self.resolvedDiscTitle = album?.displayName
                    self.rememberLookup(for: drive)
                    self.updateDriveDropdown()
                    self.appendToLog(album.map { "CD identified: \($0.displayName)" }
                        ?? "CD not found on MusicBrainz; it will be ripped as Unknown Artist / Unknown Album.")
                    self.autoStartRipping(for: drive)
                }
                return
            }
            // A pressed DVD may still be home-made (a school video from a
            // duplication service): check before looking it up as a film.
            if drive.type == .dvd {
                self.checkForHomeMadeDisc(drive) { homeMade in
                    self.identifyFilm(on: drive, homeVideoIfUnfound: homeMade)
                }
                return
            }
            self.identifyFilm(on: drive, homeVideoIfUnfound: false)
        }
    }

    func driveDetector(_ detector: DriveDetector, didEjectDisc drive: OpticalDrive) {
        DispatchQueue.main.async {
            self.detectedDrives.removeAll { $0.mountPoint == drive.mountPoint }
            self.deferredEjects.remove(devicePath: drive.devicePath)
            self.discLookups[drive.mountPoint] = nil
            self.homeVideoMounts.remove(drive.mountPoint)
            self.resolvedDiscTitle = nil
            self.resolvedAlbum = nil
            self.resolvedLikelySeries = false
            self.appendToLog("Disc ejected: \(drive.displayName)")
            self.updateDriveDropdown()
        }
    }

    /// If the disc was already ripped with the same settings, returns a short
    /// description of the existing rip (its output location); otherwise nil.
    ///
    /// Uses the central rip registry ([[RipHistoryStore]]) keyed by disc identity,
    /// which is independent of where the output files live — so it stays correct
    /// even after content routing moves a rip into a Plex library root or the
    /// user reorganizes their library. Falls back to legacy per-folder
    /// rip_complete.json markers so rips made before the registry are recognized.
    internal func findCompletedRip(for drive: OpticalDrive,
                                   mediaType: MediaRipper.MediaType,
                                   configuration: MediaRipper.RippingConfiguration) -> String? {
        let identity = DiscIdentity.compute(forDiscAt: drive.mountPoint)
        let fingerprint = ConversionQueue.settingsFingerprint(of: configuration)

        // A rip still awaiting a Movie/TV routing decision counts as done: the disc
        // has been ripped, it's just sitting in the Review Rips queue. Skip it (no
        // settings comparison — the queued rip already reflects the current library
        // layout the user is about to decide on) so re-inserting it doesn't re-rip.
        if PendingRoutingQueue.shared.containsDisc(identity: identity) {
            return "awaiting review in the Review Rips queue"
        }

        // Primary: the central registry. Match on the content fingerprint rather
        // than the exact identity so a volume-label drift on remount (e.g. macOS
        // mounting the same disc as "/Volumes/FIREFLY 1") still recognizes the disc.
        if let entry = RipHistoryStore.shared.entry(matchingFingerprintOf: identity) {
            if entry.outputIsMissing() {
                appendToLog("Previous rip of \(drive.displayName) is gone (\(entry.outputLocation)) — re-ripping.")
                return nil
            }
            if entry.settingsFingerprint == fingerprint {
                return entry.outputLocation
            }
            appendToLog("Settings changed since the last rip of \(drive.displayName) — re-ripping.")
            return nil
        }

        // Fallback: legacy per-folder marker (rips made before the registry).
        return legacyCompletedRip(for: drive, mediaType: mediaType, configuration: configuration)
    }

    /// Legacy detection: look for a rip_complete.json in the output directory (and
    /// Plex roots, in case a routed rip predates the registry). Kept for migration
    /// of rips made before the central registry existed.
    private func legacyCompletedRip(for drive: OpticalDrive,
                                    mediaType: MediaRipper.MediaType,
                                    configuration: MediaRipper.RippingConfiguration) -> String? {
        let ripper = MediaRipper()
        let folderName: String
        let mediaTypedRelative: String
        if let plexBase = ripper.plexBaseName(from: configuration) {
            folderName = plexBase
            mediaTypedRelative = plexBase
        } else {
            let movieName = ripper.extractMovieName(from: drive.mountPoint, mediaType: mediaType)
            folderName = movieName
            mediaTypedRelative = "\(mediaType.folderName)/\(movieName)"
        }

        var candidates = [ripsFolder.appending("/\(mediaTypedRelative)")]
        if settingsManager.contentRoutingEnabled {
            candidates.append(settingsManager.moviesRootDirectory.appending("/\(folderName)"))
            candidates.append(settingsManager.tvShowsRootDirectory.appending("/\(folderName)"))
        }

        for dir in candidates {
            let markerPath = dir.appending("/rip_complete.json")
            guard FileManager.default.fileExists(atPath: markerPath),
                  let contents = try? FileManager.default.contentsOfDirectory(atPath: dir),
                  contents.contains(where: { $0.hasSuffix(".mkv") }) else { continue }

            if let data = try? Data(contentsOf: URL(fileURLWithPath: markerPath)),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let savedSettings = json["settings"] as? [String: String],
               savedSettings != ConversionQueue.settingsFingerprint(of: configuration) {
                appendToLog("Settings changed since the last rip of \(drive.displayName) — re-ripping.")
                return nil
            }
            return dir
        }
        return nil
    }

    /// One-time, first-run prompt offering to set up MakeMKV for Blu-ray. Runs
    /// after the hardware-acceleration check so the two dialogs don't overlap.
    /// DVD ripping needs nothing; this is purely to make Blu-ray work later
    /// without a surprise when the user first inserts a Blu-ray disc.
    func performFirstRunMakeMKVCheck() {
        guard !settingsManager.makemkvFirstRunChecked else { return }
        settingsManager.makemkvFirstRunChecked = true

        // Already installed — clear any Gatekeeper quarantine and confirm it's wired up.
        guard !MakeMKVBackend.isInstalled else {
            if MakeMKVBackend.isQuarantined() {
                MakeMKVBackend.clearQuarantine()
            }
            appendToLog("MakeMKV detected — Blu-ray ripping is ready.")
            return
        }

        let alert = NSAlert()
        alert.messageText = "Set Up Blu-ray Support?"
        alert.informativeText = """
            Spindle rips DVDs with no setup. Blu-ray discs use AACS/BD+ \
            protection that needs MakeMKV (free during beta) to decrypt.

            You can set this up now, or skip it — DVD ripping works either way, \
            and you can add Blu-ray support later from Settings.
            """
        alert.alertStyle = .informational
        presentMakeMKVInstallOptions(on: alert, includeSkip: true)
    }

    /// Blu-ray can be ripped if MakeMKV is available (preferred) or the user has
    /// supplied a libaacs key database.
    internal func blurayDecryptionReady() -> Bool {
        if settingsManager.useMakeMKVForBluRay && MakeMKVBackend.isInstalled {
            // MakeMKV isn't notarized; if Gatekeeper has quarantined it, makemkvcon
            // is killed on launch (rips fail with exit 9 / no output). Clear it —
            // xattr is non-privileged, so we can fix this for the user directly.
            if MakeMKVBackend.isQuarantined() {
                appendToLog("MakeMKV is quarantined by macOS Gatekeeper — clearing so it can run...")
                if MakeMKVBackend.clearQuarantine() {
                    appendToLog("Cleared MakeMKV quarantine.")
                } else {
                    appendToLog("Couldn't clear MakeMKV quarantine automatically. "
                        + "Run: xattr -dr com.apple.quarantine /Applications/MakeMKV.app")
                    return false
                }
            }
            // No key on file means MakeMKV is in its 30-day trial (or has an
            // expired one). Don't block — the trial works — just set expectations.
            if !MakeMKVBackend.hasLicenseKey() {
                appendToLog("MakeMKV has no license key yet — running in free trial mode. "
                    + "If MakeMKV asks for a key, Spindle will help you get the free beta key.")
            }
            return true
        }
        let keydb = NSString(string: "~/.config/aacs/KEYDB.cfg").expandingTildeInPath
        return FileManager.default.fileExists(atPath: keydb)
    }

    private func showBluRaySetupAlert() {
        let alert = NSAlert()
        alert.messageText = "Blu-ray Ripping Needs MakeMKV"
        alert.informativeText = """
            DVDs rip with no setup, but Blu-ray discs use AACS/BD+ protection that \
            Spindle can't decrypt on its own.

            MakeMKV (free during beta) handles Blu-ray decryption, and Spindle \
            will use it automatically once it's installed. Advanced users can \
            instead supply a libaacs key database at ~/.config/aacs/KEYDB.cfg.

            The disc has been ejected. Reinsert it after installing MakeMKV.
            """
        alert.alertStyle = .informational
        presentMakeMKVInstallOptions(on: alert, includeSkip: false)
    }

    /// Adds MakeMKV install actions to an alert and runs it. The download page is
    /// the primary (durable) option; Homebrew is offered secondarily and only
    /// while the cask still works — it is deprecated for failing macOS Gatekeeper
    /// and scheduled for removal on 2026-09-01. Index-based dispatch keeps the
    /// branching correct whether or not the Homebrew option is shown.
    private func presentMakeMKVInstallOptions(on alert: NSAlert, includeSkip: Bool) {
        var actions: [() -> Void] = []

        // Primary: the official download page always works.
        alert.addButton(withTitle: "Open Download Page")
        actions.append {
            if let url = URL(string: "https://www.makemkv.com/download/") {
                NSWorkspace.shared.open(url)
            }
        }

        // Secondary: Homebrew, only before the cask's removal date.
        let brewCaskRemovalDate = ISO8601DateFormatter().date(from: "2026-09-01T00:00:00Z") ?? .distantPast
        if let brew = homebrewPath(), Date() < brewCaskRemovalDate {
            alert.addButton(withTitle: "Install with Homebrew")
            actions.append { [weak self] in self?.installMakeMKVWithHomebrew(brewPath: brew) }
        }

        alert.addButton(withTitle: includeSkip ? "Skip for Now" : "Cancel")
        actions.append { }

        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if index >= 0 && index < actions.count {
            actions[index]()
        }
    }

    /// Path to the Homebrew binary if installed (Apple Silicon or Intel location).
    private func homebrewPath() -> String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Install MakeMKV via `brew install --cask makemkv` in Terminal, so the user
    /// can watch progress and enter their password if prompted. We don't run
    /// privileged installs silently on the user's behalf.
    ///
    /// The cask is deprecated (fails macOS Gatekeeper) and slated for removal on
    /// 2026-09-01; `--no-quarantine` avoids the quarantine flag so the installed
    /// app launches without a Gatekeeper block. After removal, users should use
    /// the download page instead.
    private func installMakeMKVWithHomebrew(brewPath: String) {
        appendToLog("Opening Terminal to install MakeMKV via Homebrew...")
        let command = "\(brewPath) install --cask --no-quarantine makemkv"
        let script = """
            tell application "Terminal"
                activate
                do script "\(command)"
            end tell
            """
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = ["-e", script]
        do {
            try osa.run()
            appendToLog("MakeMKV install started in Terminal. Reinsert the disc when it finishes.")
        } catch {
            appendToLog("Couldn't open Terminal automatically. Run: \(command)")
            if let url = URL(string: "https://www.makemkv.com/download/") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// The installed MakeMKV build has expired: a key won't help, so point the
    /// user at the download page (key entry stays available in case they have
    /// a purchased key, which does unlock older versions).
    private func presentMakeMKVUpdateNeeded(detail: String) {
        let alert = NSAlert()
        alert.messageText = "MakeMKV Needs Updating"
        alert.informativeText = """
            MakeMKV reported: \(detail)

            This copy of MakeMKV is an expired beta, and a free beta key won't \
            unlock it. Spindle can download the current version from \
            makemkv.com and install it into Applications for you (about 45 MB). \
            MakeMKV's own license applies to the installed copy.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Download & Install")
        alert.addButton(withTitle: "Open Download Page")
        alert.addButton(withTitle: "Enter Key…")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            installMakeMKVUpdate()
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(MakeMKVBackend.downloadURL)
            appendToLog("Opened the MakeMKV download page. Install the update, then re-insert the disc.")
        case .alertThirdButtonReturn:
            promptForMakeMKVKey()
        default:
            appendToLog("MakeMKV needs updating — rip skipped for now.")
        }
    }

    private func installMakeMKVUpdate() {
        appendToLog("Updating MakeMKV (was \(MakeMKVInstaller.installedVersion() ?? "not installed"))...")
        setDiscStatus("Updating MakeMKV…")
        MakeMKVInstaller().install(
            onStatus: { [weak self] status in
                DispatchQueue.main.async { self?.appendToLog(status); self?.setDiscStatus(status) }
            },
            completion: { [weak self] result in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    switch result {
                    case .success(let version):
                        self.appendToLog("MakeMKV \(version) installed.")
                        self.setDiscStatus("MakeMKV \(version) installed")
                        let done = NSAlert()
                        done.messageText = "MakeMKV \(version) Installed"
                        done.informativeText = "Rip the disc again now?"
                        done.addButton(withTitle: "Rip Now")
                        done.addButton(withTitle: "Later")
                        if done.runModal() == .alertFirstButtonReturn { self.startRipping() }
                    case .failure(let error):
                        self.appendToLog("MakeMKV update failed: \(error.localizedDescription)")
                        self.setDiscStatus("MakeMKV update failed")
                        self.showAlert(title: "MakeMKV Update Failed",
                                       message: error.localizedDescription
                                        + "\n\nYou can install it from makemkv.com/download instead.")
                    }
                }
            })
    }

    /// Shown when makemkvcon refused to rip for licensing reasons (expired
    /// 30-day trial, expired beta build, or expired/invalid beta key). Offers
    /// the free beta key (fetched from the MakeMKV forum, where the developer
    /// publishes it for this purpose), manual key entry, or purchase.
    func presentMakeMKVRegistrationOptions(detail: String) {
        if MakeMKVBackend.isOutdatedVersionMessage(detail) {
            presentMakeMKVUpdateNeeded(detail: detail)
            return
        }
        let alert = NSAlert()
        alert.messageText = "MakeMKV Needs a License Key"
        alert.informativeText = """
            MakeMKV reported: \(detail)

            MakeMKV needs a current license key to rip. A lifetime license \
            ($60) never expires and supports MakeMKV's developer, who single-handedly \
            keeps Blu-ray and UHD decryption working. While MakeMKV is in beta, a \
            free key is also published on the forum, but it rotates every couple of \
            months, so you'll need to refresh it periodically.

            After registering, re-insert the disc to rip it. (DVDs only use \
            MakeMKV if "Also use MakeMKV for DVDs" is on in Settings.)
            """
        alert.alertStyle = .warning
        // Buy first so it's the highlighted default — we nudge toward supporting
        // the developer, with the free key still one click away for those who need it.
        alert.addButton(withTitle: "Buy a License")
        alert.addButton(withTitle: "Get Free Beta Key")
        alert.addButton(withTitle: "Enter Key…")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSWorkspace.shared.open(MakeMKVBackend.purchaseURL)
            appendToLog("Opened the MakeMKV purchase page (\(MakeMKVBackend.purchaseURL.absoluteString)). "
                + "After buying, use Enter Key to register your license.")
        case .alertSecondButtonReturn:
            fetchAndApplyBetaKey()
        case .alertThirdButtonReturn:
            promptForMakeMKVKey()
        default:
            appendToLog("MakeMKV needs a key — rip skipped for now.")
        }
    }

    /// Fetch the current free beta key from the MakeMKV forum, show it to the
    /// user for confirmation, and register it only if they approve. Falls back
    /// to opening the forum thread in the browser if the key can't be found
    /// automatically (layout change, no network).
    private func fetchAndApplyBetaKey() {
        appendToLog("Fetching the current MakeMKV beta key from forum.makemkv.com...")
        MakeMKVBackend.fetchBetaKey { [weak self] key in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let key = key else {
                    self.appendToLog("Couldn't find the beta key automatically — opening the forum thread. "
                        + "Copy the key from the first post, then use Enter Key.")
                    NSWorkspace.shared.open(MakeMKVBackend.betaKeyForumURL)
                    self.promptForMakeMKVKey()
                    return
                }
                self.confirmAndApplyBetaKey(key)
            }
        }
    }

    /// Show the fetched beta key and register it only on explicit confirmation,
    /// so the network fetch + `makemkvcon reg` never happen invisibly. The key
    /// is pre-filled but editable, in case the user wants to paste a different
    /// one instead.
    ///
    /// This dialog is also where we encourage buying a license: the free beta
    /// key is generously provided by MakeMKV's developer, and a one-time
    /// purchase both removes the every-couple-of-months key rotation and
    /// supports the work that makes Blu-ray ripping possible at all.
    private func confirmAndApplyBetaKey(_ key: String) {
        let alert = NSAlert()
        alert.messageText = "Register This Free MakeMKV Beta Key?"
        alert.informativeText = """
            Fetched the current free beta key from the MakeMKV forum. Review it \
            below and register it, or cancel.

            This key is provided free by MakeMKV's developer and rotates every \
            couple of months, so you'll need a fresh one periodically. If you rip \
            Blu-rays regularly, please consider buying a lifetime license — it \
            never expires and directly supports the person who single-handedly \
            keeps Blu-ray/UHD decryption working.
            """
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 380, height: 24))
        field.stringValue = key
        alert.accessoryView = field
        alert.addButton(withTitle: "Register Free Key")
        alert.addButton(withTitle: "Buy a License Instead")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let confirmed = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !confirmed.isEmpty else { return }
            applyMakeMKVKey(confirmed, source: "beta key from the MakeMKV forum")
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(MakeMKVBackend.purchaseURL)
            appendToLog("Opened the MakeMKV purchase page (\(MakeMKVBackend.purchaseURL.absoluteString)). "
                + "After buying, use Enter Key to register your license.")
        default:
            appendToLog("Beta key registration cancelled.")
        }
    }

    /// Modal prompt to paste a MakeMKV key (purchased or copied from the forum).
    /// Offers a direct path to buy a license, so purchasing is always one click
    /// away from the place a key is entered.
    private func promptForMakeMKVKey() {
        let alert = NSAlert()
        alert.messageText = "Enter MakeMKV License Key"
        alert.informativeText = """
            Paste the key (starts with "T-"). It is stored by MakeMKV itself.

            Don't have one? A lifetime license never expires and supports \
            MakeMKV's developer — or grab the current free beta key from the forum.
            """
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = "T-..."
        alert.accessoryView = field
        alert.addButton(withTitle: "Register")
        alert.addButton(withTitle: "Buy a License")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return }
            applyMakeMKVKey(key, source: "entered key")
        case .alertSecondButtonReturn:
            NSWorkspace.shared.open(MakeMKVBackend.purchaseURL)
            appendToLog("Opened the MakeMKV purchase page. Return here with your key to register it.")
        default:
            break
        }
    }

    /// Register a key with makemkvcon and, on success, offer to restart the rip
    /// (the disc is normally still in the drive after a licensing failure).
    private func applyMakeMKVKey(_ key: String, source: String) {
        if MakeMKVBackend.register(key: key) {
            appendToLog("MakeMKV \(source) registered successfully.")
            let alert = NSAlert()
            alert.messageText = "MakeMKV Key Registered"
            alert.informativeText = "MakeMKV is unlocked. Start the rip again now?"
            alert.addButton(withTitle: "Rip Now")
            alert.addButton(withTitle: "Later")
            if alert.runModal() == .alertFirstButtonReturn {
                startRipping()
            }
        } else {
            appendToLog("MakeMKV rejected the \(source). It may have expired — "
                + "check for a newer key or a MakeMKV update.")
            showAlert(title: "Key Not Accepted",
                      message: "MakeMKV rejected the key. Beta keys expire every couple of months — "
                        + "make sure you have the current one, or update MakeMKV itself.")
        }
    }

    internal func autoStartRipping(for drive: OpticalDrive) {
        // An import that ends here without a rip (skipped, or can't start) is done.
        let isImport = ImportSources.shared.contains(drive.mountPoint)
        defer {
            if isImport, !conversionQueue.hasActiveJob(forSourcePath: drive.mountPoint) {
                finishImport(at: drive.mountPoint)
            }
        }
        guard settingsManager.autoRipEnabled || isImport else {
            appendToLog("Auto-ripping is disabled. Click 'Start Ripping' to manually start ripping.")
            return
        }

        guard !wasRenamedAway(drive) else { return }
        guard !conversionQueue.hasActiveJob(forSourcePath: drive.mountPoint) else {
            appendToLog("Skipping auto-rip: job already active for \(drive.displayName)")
            return
        }

        guard !ripsFolder.isEmpty else {
            showAlert(title: "Error", message: "Choose a Rips Folder in Settings for auto-ripping.")
            return
        }

        // Check if FFmpeg is available
        installFFmpegIfNeeded()

        // Detect media type
        let mediaRipper = MediaRipper()
        let mediaType = mediaRipper.detectMediaType(path: drive.mountPoint)

        // Blu-ray needs MakeMKV (or a libaacs key database). If neither is set up,
        // don't start a rip that will fail — tell the user how to fix it.
        if mediaType == .bluray || mediaType == .bluray4K {
            guard blurayDecryptionReady() else {
                appendToLog("Blu-ray detected but no decryption backend is available.")
                showBluRaySetupAlert()
                if settingsManager.autoEjectEnabled, !isImport { ejectCurrentDisk() }
                return
            }
        }

        appendToLog("Auto-starting rip of \(drive.displayName)...")

        let configuration = ripConfiguration(for: mediaType, mountPoint: drive.mountPoint)

        // Skip discs already ripped with the same settings; a settings change
        // re-rips automatically. Hold Option on insert (or use Start Ripping)
        // to force a re-rip.
        if settingsManager.skipRippedDiscs {
            if NSEvent.modifierFlags.contains(.option) {
                appendToLog("Option key held — forcing re-rip of \(drive.displayName).")
            } else if let existingDir = findCompletedRip(
                for: drive, mediaType: mediaType, configuration: configuration) {
                appendToLog("Already ripped with current settings — skipping: \(existingDir)")
                Logger.shared.log("Skipped \(drive.displayName): already ripped with current settings (\(existingDir))"
                    + (settingsManager.autoEjectEnabled ? "; ejecting" : ""), level: .info, category: .general)
                appendToLog("Hold ⌥ while inserting, or click Start Ripping, to rip again.")
                if settingsManager.autoEjectEnabled {
                    // Eject the disc that was just inserted — not whatever the
                    // drive dropdown happens to point at (ejectCurrentDisk uses
                    // the dropdown selection, which may differ).
                    appendToLog("Auto-ejecting \(drive.displayName)...")
                    ejectWhenPossible(devicePath: drive.devicePath, name: drive.displayName)
                }
                return
            }
        }

        saveCurrentSettings()

        let autoRipTitle = queueTitle(for: drive, configuration: configuration)
        appendToLog("Queued: \(autoRipTitle) (\(drive.type.displayName))")

        conversionQueue.addJob(
            sourcePath: drive.mountPoint,
            outputDirectory: configuration.outputDirectory,
            configuration: configuration,
            mediaType: mediaType,
            discTitle: autoRipTitle
        )
    }
}

// MARK: - ConversionQueueEjectionDelegate

extension MainViewController: ConversionQueueEjectionDelegate {
    func queueShouldEjectDisc(sourcePath: String) {
        // An import is read: it's done, whatever the eject setting.
        if finishImport(at: sourcePath) { return }
        // Only eject if auto-eject is enabled
        guard settingsManager.autoEjectEnabled else {
            appendToLog("Disc reading complete. Auto-eject is disabled - manual ejection required.")
            return
        }

        // Find the drive that matches the source path
        if let drive = detectedDrives.first(where: { $0.mountPoint == sourcePath }) {
            appendToLog("Auto-ejecting \(drive.displayName) after successful extraction...")
            ejectWhenPossible(devicePath: drive.devicePath, name: drive.displayName)
        } else {
            appendToLog("Disc reading complete. Could not find drive for auto-ejection.")
        }
    }

}

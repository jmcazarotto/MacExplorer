import AppKit
import ExplorerCore
import ObjectiveC.runtime
import Testing
@testable import ExplorerApp

@MainActor
private final class TestDraggingInfo: NSObject, @preconcurrency NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint = .zero
    var draggedImage: NSImage?
    var draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber: Int = 1
    var animatesToDestination = false
    var draggingFormation: NSDraggingFormation = .default
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(window: NSWindow?, mask: NSDragOperation = [.copy, .move], location: NSPoint, pasteboard: NSPasteboard, source: Any?) {
        draggingDestinationWindow = window
        draggingSourceOperationMask = mask
        draggingLocation = location
        draggingPasteboard = pasteboard
        draggingSource = source
    }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:], using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

private struct UncheckedViewRef: @unchecked Sendable {
    let view: AnyObject
    let rect: NSRect
    let expected: NSRect
}

@Suite @MainActor
struct MultiFileDragTests {
    private func makeBrowserWindow(url: URL, mode: FileViewMode = .extraLarge, grouping: FileGrouping = FileGrouping()) -> (NSWindow, BrowserViewController) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = Surface(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        window.contentView = host

        let browser = BrowserViewController(urls: [url], active: 0)
        browser.tab.viewMode = mode
        browser.tab.grouping = grouping
        browser.view.frame = host.bounds
        browser.view.autoresizingMask = [.width, .height]
        host.addSubview(browser.view)
        return (window, browser)
    }

    private func finish(_ browser: BrowserViewController) async {
        await browser.tab.loadTask?.value
        await browser.tab.searchTask?.value
        await browser.tab.sortTask?.value
    }

    @Test(arguments: [FileGroupKey.none, .kind])
    func multiFileSelectionAndConcurrentDragFrameConversionAcrossAllViewModes(_ groupKey: FileGroupKey) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Explorer-MultiDrag-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Subfolder"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: root.appendingPathComponent("first.txt"))
        try Data("beta".utf8).write(to: root.appendingPathComponent("second.txt"))
        try Data("gamma".utf8).write(to: root.appendingPathComponent("image.png"))

        let (window, browser) = makeBrowserWindow(url: root, grouping: FileGrouping(key: groupKey))
        defer {
            browser.suspend()
            window.close()
            try? FileManager.default.removeItem(at: root)
        }

        await finish(browser)

        for mode in FileViewMode.allCases {
            browser.tab.viewMode = mode
            browser.applyPresentationMode()
            browser.applyView()
            await finish(browser)
            window.layoutIfNeeded()
            browser.view.layoutSubtreeIfNeeded()

            let event = try #require(NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: NSPoint(x: 200, y: 300),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))

            var viewsToConvert: [(NSView, NSRect)] = []
            if mode.usesTable {
                let itemRows = (0..<browser.table.numberOfRows).filter { browser.file(atRow: $0) != nil }
                #expect(itemRows.count == 4)
                browser.table.selectRowIndexes(IndexSet(itemRows), byExtendingSelection: false)
                #expect(browser.selectedItems.count == 4)

                let writers = itemRows.compactMap { browser.tableView(browser.table, pasteboardWriterForRow: $0) as? NSURL }
                #expect(writers.count == 4)

                var offset = NSPoint.zero
                let dragImage = browser.table.dragImageForRows(
                    with: IndexSet(itemRows),
                    tableColumns: browser.table.tableColumns.filter { !$0.isHidden },
                    event: event,
                    offset: &offset
                )
                #expect(dragImage.size.width > 0)

                for row in itemRows {
                    viewsToConvert.append((browser.table, browser.table.rect(ofRow: row)))
                    if let cell = browser.table.view(atColumn: 0, row: row, makeIfNecessary: true) {
                        viewsToConvert.append((cell, cell.bounds))
                        for subview in cell.subviews {
                            viewsToConvert.append((subview, subview.frame))
                        }
                    }
                }
            } else {
                var allPaths: Set<IndexPath> = []
                for section in 0..<browser.collection.numberOfSections {
                    for item in 0..<browser.collection.numberOfItems(inSection: section) {
                        allPaths.insert(IndexPath(item: item, section: section))
                    }
                }
                #expect(allPaths.count == 4)
                browser.collection.selectionIndexPaths = allPaths
                browser.iconSelectionChanged()
                #expect(browser.selectedItems.count == 4)

                let writers = allPaths.sorted().compactMap { browser.collectionView(browser.collection, pasteboardWriterForItemAt: $0) as? NSURL }
                #expect(writers.count == 4)

                var offset = NSPoint.zero
                let dragImage = browser.collection.draggingImageForItems(at: allPaths, with: event, offset: &offset)
                #expect(dragImage.size.width > 0)

                for path in allPaths.sorted() {
                    let frame = browser.collection.layoutAttributesForItem(at: path)?.frame ?? .zero
                    viewsToConvert.append((browser.collection, frame))
                    if let item = browser.collection.item(at: path) {
                        viewsToConvert.append((item.view, item.view.bounds))
                        for subview in item.view.subviews {
                            viewsToConvert.append((subview, subview.frame))
                        }
                    }
                }
            }

            // AppKit's -[NSView beginDraggingSessionWithItems:event:source:] converts each item's
            // draggingFrame to window coordinates concurrently across GCD worker threads when
            // dragging multiple items, invoking -[NSView isFlipped] on every ancestor view.
            let checks = viewsToConvert.map { UncheckedViewRef(view: $0.0, rect: $0.1, expected: $0.0.convert($0.1, to: nil)) }
            await Task.detached {
                let selector = NSSelectorFromString("convertRect:toView:")
                let method = class_getInstanceMethod(NSView.self, selector)!
                typealias ConvertRectIMP = @convention(c) (AnyObject, Selector, NSRect, AnyObject?) -> NSRect
                let convertRect = unsafeBitCast(method_getImplementation(method), to: ConvertRectIMP.self)
                DispatchQueue.concurrentPerform(iterations: checks.count * 4) { index in
                    let entry = checks[index % checks.count]
                    let converted = convertRect(entry.view, selector, entry.rect, nil)
                    precondition(converted == entry.expected)
                }
            }.value
        }
    }

    @Test func iconViewMultiFileDropValidationHandlesEmptyFolderBackgroundAndSubfolder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Explorer-IconDrop-\(UUID())")
        let sourceFolder = root.appendingPathComponent("Source")
        let emptyFolder = root.appendingPathComponent("Empty")
        let targetFolder = root.appendingPathComponent("Target")
        let nestedFolder = targetFolder.appendingPathComponent("Nested")
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedFolder, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: targetFolder.appendingPathComponent("existing.txt"))
        let draggedURLs = try (1...3).map { index -> URL in
            let url = sourceFolder.appendingPathComponent("file\(index).txt")
            try Data("item\(index)".utf8).write(to: url)
            return url
        }

        let (window, browser) = makeBrowserWindow(url: emptyFolder, mode: .extraLarge)
        defer {
            browser.suspend()
            window.close()
            try? FileManager.default.removeItem(at: root)
        }

        await finish(browser)
        window.layoutIfNeeded()
        browser.view.layoutSubtreeIfNeeded()
        #expect(browser.collection.numberOfSections == 0)
        #expect(browser.file(at: IndexPath()) == nil)

        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.writeObjects(draggedURLs as [NSURL])

        // Hovering and preparing a multi-file drop over an empty folder in icon view must not
        // request an unregistered inter-item gap supplementary view or trap on empty IndexPath.
        let emptyDrop = TestDraggingInfo(
            window: window,
            location: browser.collection.convert(NSPoint(x: 100, y: 100), to: nil),
            pasteboard: pasteboard,
            source: browser.collection
        )
        #expect(browser.collection.draggingEntered(emptyDrop) == .move)
        #expect(browser.collection.draggingUpdated(emptyDrop) == .move)
        #expect(browser.collection.prepareForDragOperation(emptyDrop))
        #expect(FileDrag.plan(emptyDrop, to: emptyFolder)?.destination == emptyFolder.standardizedFileURL)
        browser.collection.draggingExited(emptyDrop)

        // Hovering over folder background vs a navigable subfolder tile in a populated icon view.
        browser.navigate(targetFolder)
        await finish(browser)
        window.layoutIfNeeded()
        browser.view.layoutSubtreeIfNeeded()

        let backgroundPoint = browser.collection.convert(
            NSPoint(x: browser.collection.bounds.maxX - 8, y: browser.collection.bounds.maxY - 8),
            to: nil
        )
        let backgroundDrop = TestDraggingInfo(
            window: window,
            location: backgroundPoint,
            pasteboard: pasteboard,
            source: browser.collection
        )
        #expect(browser.collection.draggingEntered(backgroundDrop) == .move)
        #expect(browser.collection.prepareForDragOperation(backgroundDrop))
        browser.collection.draggingExited(backgroundDrop)

        let nestedIndex = try #require(browser.tab.visible.firstIndex { $0.name == "Nested" })
        let nestedPath = try #require(browser.iconPath(for: nestedIndex))
        let nestedFrame = try #require(browser.collection.layoutAttributesForItem(at: nestedPath)?.frame)
        let nestedDrop = TestDraggingInfo(
            window: window,
            location: browser.collection.convert(NSPoint(x: nestedFrame.midX, y: nestedFrame.midY), to: nil),
            pasteboard: pasteboard,
            source: browser.collection
        )
        #expect(browser.collection.draggingEntered(nestedDrop) == .move)
        #expect(browser.collection.prepareForDragOperation(nestedDrop))
        #expect(FileDrag.plan(nestedDrop, to: nestedFolder)?.destination == nestedFolder.standardizedFileURL)
        browser.collection.draggingExited(nestedDrop)
    }
}

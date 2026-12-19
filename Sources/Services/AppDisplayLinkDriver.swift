import SwiftUI
import Metal
import QuartzCore

/// AppKit owns the display-to-screen association while rendering remains off
/// the main thread. At most one render can be queued per driver, preventing a
/// slow frame from building an unbounded callback backlog.
final class AppDisplayLinkDriver: NSObject, @unchecked Sendable {
    private var targetTimestamp = 0.0
    private var refreshPeriod = 0.0
    private let callback: (CFTimeInterval, CFTimeInterval) -> Void
    private let renderQueue: DispatchQueue
    private let renderQueueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()
    private var displayLink: CADisplayLink?
    private var boundScreen: NSScreen?
    private var renderScheduled = false
    private var invalidated = false

    init(label: String, callback: @escaping (CFTimeInterval, CFTimeInterval) -> Void) {
        self.callback = callback
        self.renderQueue = DispatchQueue(label: label, qos: .userInteractive)
        self.renderQueue.setSpecific(key: renderQueueKey, value: 1)
    }

    @MainActor
    func start(for view: NSView) {
        install(
            view.displayLink(target: self, selector: #selector(displayLinkDidFire(_:))),
            boundScreen: nil
        )
    }

    @MainActor
    func start(for screen: NSScreen) {
        rebind(to: screen)
    }

    @MainActor
    func rebind(to screen: NSScreen) {
        stateLock.lock()
        guard !invalidated else {
            stateLock.unlock()
            return
        }
        if boundScreen === screen, displayLink != nil {
            stateLock.unlock()
            return
        }
        if let previousLink = displayLink {
            DisplayLinkScheduler.shared.enqueue { previousLink.invalidate() }
        }
        displayLink = nil
        boundScreen = nil
        stateLock.unlock()

        install(
            screen.displayLink(target: self, selector: #selector(displayLinkDidFire(_:))),
            boundScreen: screen
        )
    }

    func stop(waitForRender: Bool = false) {
        stateLock.lock()
        invalidated = true
        if let installed = displayLink {
            DisplayLinkScheduler.shared.enqueue { installed.invalidate() }
        }
        displayLink = nil
        boundScreen = nil
        stateLock.unlock()

        // FFmpeg teardown needs a drained callback queue, while view teardown
        // uses its own invalidation/session guards and must never block main on
        // CAMetalLayer.nextDrawable().
        if waitForRender, DispatchQueue.getSpecific(key: renderQueueKey) == nil {
            renderQueue.sync {}
        }
    }

    @MainActor
    private func install(_ link: CADisplayLink, boundScreen: NSScreen?) {
        stateLock.lock()
        guard !invalidated, displayLink == nil else {
            stateLock.unlock()
            link.invalidate()
            return
        }
        displayLink = link
        self.boundScreen = boundScreen
        // Registration and invalidation are ordered under the same lock.
        // The run loop must never wait for a render or for AppKit.
        DisplayLinkScheduler.shared.enqueue { link.add(to: .current, forMode: .common) }
        stateLock.unlock()
    }

    @objc private func displayLinkDidFire(_ link: CADisplayLink) {
        stateLock.lock()
        guard !invalidated, displayLink === link else {
            stateLock.unlock()
            return
        }
        // Update a pending request in place. Never queue a backlog of old vsyncs.
        targetTimestamp = link.targetTimestamp
        refreshPeriod = link.targetTimestamp - link.timestamp
        guard !renderScheduled else {
            stateLock.unlock()
            return
        }
        renderScheduled = true
        stateLock.unlock()
        renderQueue.async { [weak self, weak link] in
            guard let self else { return }
            self.stateLock.lock()
            let current = !self.invalidated && link != nil && self.displayLink === link
            let goal = self.targetTimestamp
            let period = self.refreshPeriod
            self.stateLock.unlock()
            if current { self.callback(goal, period) }
            self.stateLock.withLock { self.renderScheduled = false }
        }
    }
}

/// Keeps display-link throttling on a stable target timeline instead of
/// anchoring each frame to the previous callback's jittered timestamp.
struct DisplayLinkFrameThrottle {
    private var nextRenderTime: Double = 0

    mutating func reset() {
        nextRenderTime = 0
    }

    mutating func shouldRender(at now: Double, interval: Double) -> Bool {
        let tolerance = min(0.0015, interval * 0.1)

        if nextRenderTime == 0 {
            nextRenderTime = now + interval
            return true
        }

        guard now + tolerance >= nextRenderTime else { return false }

        repeat {
            nextRenderTime += interval
        } while nextRenderTime <= now

        return true
    }
}

/// Master views use the same origin, but each remembers its own last output.
/// A skipped callback never moves subsequent deadlines or creates a burst.
struct MasterDisplayCadence {
    private var lastSlot: Double?
    private var lastTarget = 0.0
    private var lastRefresh: Double?
    private var previousDivisor = 0.0

    mutating func reset() {
        lastSlot = nil
        lastTarget = 0
        lastRefresh = nil
        previousDivisor = 0
    }

    mutating func isDue(target: Double, period: Double, interval: Double, origin: Double) -> Bool {
        guard target.isFinite, interval > 0, target > lastTarget else { return false }
        let elapsed = target - lastTarget
        lastTarget = target
        // Quantize the ideal deadline to the nearest available refresh.
        // Retain the preceding frame on all other refreshes. Computing the
        // slot from the original timeline keeps fractional periods (24/60).
        let step = period.isFinite && period > 0 ? min(period, interval) : 0
        var slot = floor(((target - origin) + 0.5 * step) / interval + 1e-7)
        // At an integer divisor of the refresh rate, tiny timestamp changes
        // near the half-refresh boundary can alternate 1 and 3 ticks instead
        // of holding for 2. Preserve the previous phase within 1 ms. Compare
        // with the absolute timeline every time so drift still gets corrected.
        let ratio = step > 0 ? interval / step : 0
        let divisor = ratio.rounded()
        if divisor >= 2, divisor <= 10, abs(ratio - divisor) < 0.04 * divisor {
            let quantum = interval / divisor
            let relative = target - origin
            var index = (relative / quantum).rounded()
            if let lastRefresh, previousDivisor == divisor, elapsed < 0.1 {
                let proposed = lastRefresh + (elapsed / quantum).rounded()
                if abs(relative - proposed * quantum) <= quantum * 0.5 + min(0.001, quantum * 0.1) {
                    index = proposed
                }
            }
            lastRefresh = index
            previousDivisor = divisor
            slot = floor(index / divisor)
        } else {
            lastRefresh = nil
        }
        if let previous = lastSlot, previous >= slot { return false }
        lastSlot = slot
        return true
    }
}

/// All display links share this thread. Only the lightweight scheduling
/// callback runs here. Each renderer keeps its own serial work queue.
private final class DisplayLinkScheduler: @unchecked Sendable {
    static let shared = DisplayLinkScheduler()
    private let loop: CFRunLoop

    private final class Startup: @unchecked Sendable {
        var loop: CFRunLoop?
        let ready = DispatchSemaphore(value: 0)
    }

    private init() {
        let startup = Startup()
        let thread = Thread {
            let worker = RunLoop.current
            let keepAlive = NSMachPort()
            worker.add(keepAlive, forMode: .default)
            startup.loop = CFRunLoopGetCurrent()
            startup.ready.signal()
            while true {
                autoreleasepool { _ = worker.run(mode: .default, before: .distantFuture) }
            }
        }
        thread.name = "com.bada.VJDeck.display-link"
        thread.qualityOfService = .userInteractive
        thread.start()
        startup.ready.wait()
        loop = startup.loop!
    }

    func enqueue(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }
}

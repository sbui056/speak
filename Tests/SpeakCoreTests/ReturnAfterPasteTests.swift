import Testing
@testable import SpeakCore

@Suite(.timeLimit(.minutes(1)))
struct ReturnAfterPasteTests {
    let clock = TestClock()
    let env = FakeDeliveryEnvironment()
    let pasteboard = FakePasteboard()
    var deliverer: Deliverer { Deliverer(env: env, pasteboard: pasteboard, clock: clock) }

    /// The context captured at press, with the same focused element as now.
    func pressContext() async -> PressContext {
        PressContext(pid: await env.frontmostPID(), focus: await env.focusedElement())
    }

    /// Pastes "Hi" with auto-submit on and runs the clock until delivery finishes.
    func deliverWithReturn(_ d: Deliverer, context: PressContext) async -> DeliveryOutcome? {
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        return await clock.drive(task)
    }

    @Test func offByDefault() async {
        let d = deliverer
        #expect(await d.deliver("Hi", context: await pressContext()) == .inserted)
        await clock.advance(by: Constants.returnSettleSlow * 2)
        #expect(env.pastes.count == 1)
        #expect(env.returns == 0)
    }

    @Test func pressesReturnAfterTheSettleDelay() async {
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        await clock.advance(by: Constants.returnSettle - .milliseconds(30))
        #expect(env.returns == 0)
        #expect(await clock.drive(task) == .inserted)
        #expect(env.returns == 1)
    }

    @Test func slowAppsWaitLongerBeforeReturn() async {
        env.update { $0.bundleID = "com.microsoft.rdc.macos" }
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        await clock.advance(by: Constants.returnSettle + .milliseconds(100))
        #expect(env.returns == 0)
        #expect(await clock.drive(task) == .inserted)
        #expect(env.returns == 1)
        #expect(clock.elapsed >= Constants.returnSettleSlow)
    }

    @Test func noReturnWhenTheTextIsCopiedInstead() async {
        env.update { $0.accessibilityTrusted = false }
        let d = deliverer
        #expect(await deliverWithReturn(d, context: await pressContext()) == .copied(.accessibility))
        #expect(env.returns == 0)
    }

    @Test func noReturnForEmptyText() async {
        let d = deliverer
        #expect(await deliverWithReturn(d, context: await pressContext()) == .empty)
        #expect(env.returns == 0)
    }

    @Test func noReturnInTheSettingsTestField() async {
        env.update { $0.frontmostPID = nil }
        let d = deliverer
        let context = await d.captureOwnFieldContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await clock.drive(task) == .inserted)
        #expect(env.pastes.count == 1)
        #expect(env.returns == 0)
    }

    @Test func noReturnWhenCancelledDuringTheSettleDelay() async {
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        await clock.advance(by: .milliseconds(50))
        task.cancel()
        _ = await clock.drive(task)
        await clock.advance(by: Constants.returnSettle * 2)
        #expect(env.returns == 0)
    }

    @Test func noReturnWhenTheFrontmostAppChanged() async {
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        env.update { $0.frontmostPID = 200 }
        #expect(await clock.drive(task) == .inserted)
        #expect(env.returns == 0)
    }

    @Test func noReturnWhileAModifierIsHeld() async {
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        // Shift, not Command: releasing the Command left by Speak's own paste must not clear it.
        env.update { $0.modifierPolls = 1000; $0.shiftHeldInFake = true } // held through the whole wait
        #expect(await clock.drive(task) == .inserted)
        #expect(env.returns == 0)
    }

    /// Speak's own synthetic paste leaves Command showing as down. It is released once the
    /// paste has landed, and Return is then pressed.
    @Test func returnIsPressedWhenThePasteLeftCommandDown() async {
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        env.update { $0.modifierPolls = 1000 } // Command stuck down after the paste
        #expect(await clock.drive(task) == .inserted)
        #expect(env.commandReleases == 1)
        #expect(env.returns == 1)
        #expect(await d.lastReturnNote?.hasPrefix("sent") == true)
    }

    @Test func undoIsWithdrawnAfterReturn() async {
        let d = deliverer
        #expect(await deliverWithReturn(d, context: await pressContext()) == .inserted)
        #expect(env.returns == 1)
        #expect(!(await d.canUndo))
        #expect(await d.undoDiagnostics() == "offer=none skip=return pressed")
    }

    @Test func undoStaysWhenReturnIsSkipped() async {
        let d = deliverer
        let context = await pressContext()
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        env.update { $0.frontmostPID = 200 }
        #expect(await clock.drive(task) == .inserted)
        #expect(await d.canUndo)
    }

    @Test func clipboardIsStillRestoredAfterReturn() async {
        let d = deliverer
        #expect(await deliverWithReturn(d, context: await pressContext()) == .inserted)
        #expect(env.returns == 1)
        #expect(pasteboard.text == "Hi")
        await clock.advance(by: Constants.restore * 2)
        #expect(pasteboard.text == "banana")
    }
}

@Suite(.timeLimit(.minutes(1)))
struct ReturnAfterPasteModifierTests {
    let clock = TestClock()
    let env = FakeDeliveryEnvironment()
    let pasteboard = FakePasteboard()

    /// Command still showing as down right after the synthetic ⌘V clears shortly after:
    /// Return is pressed once it does, instead of being skipped.
    @Test func returnWaitsForModifiersThatClearAfterThePaste() async {
        let d = Deliverer(env: env, pasteboard: pasteboard, clock: clock)
        let context = PressContext(pid: await env.frontmostPID(), focus: await env.focusedElement())
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        env.update { $0.modifierPolls = 3 } // still down for the first polls after the settle delay
        #expect(await clock.drive(task) == .inserted)
        #expect(env.returns == 1)
        #expect(await d.lastReturnNote?.hasPrefix("sent") == true)
    }

    /// A modifier the user keeps holding still stops Return, and the log says why.
    @Test func returnIsSkippedWhenModifiersStayDown() async {
        let d = Deliverer(env: env, pasteboard: pasteboard, clock: clock)
        let context = PressContext(pid: await env.frontmostPID(), focus: await env.focusedElement())
        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 1 })
        env.update { $0.modifierPolls = 1000; $0.shiftHeldInFake = true } // Shift, which the Command release leaves alone
        #expect(await clock.drive(task) == .inserted)
        #expect(env.returns == 0)
        #expect(await d.lastReturnNote?.hasPrefix("skipped modifiersDown") == true)
    }

    @Test func skipReasonsAreRecordedForLogs() async {
        let d = Deliverer(env: env, pasteboard: pasteboard, clock: clock)
        let context = PressContext(pid: await env.frontmostPID(), focus: await env.focusedElement())
        #expect(await d.deliver("Hi", context: context) == .inserted)
        #expect(await d.lastReturnNote == "skipped disabled")

        let task = Task { await d.deliver("Hi", context: context, pressReturn: true) }
        #expect(await eventually { env.pastes.count == 2 })
        env.update { $0.frontmostPID = 200 }
        #expect(await clock.drive(task) == .inserted)
        #expect(await d.lastReturnNote?.hasPrefix("skipped appChanged") == true)
        #expect(env.returns == 0)
    }
}

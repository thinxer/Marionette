// Copyright © 2026 Turing Software, LLC
// SPDX-License-Identifier: Apache-2.0

import Foundation
import RemoteDesktopCore
import RemoteDesktopInteraction
import RemoteDesktopSimulated
import Testing
@testable import MarionetteKit

private extension SimulatedSession {
    var scrolls: [ScrollEvent] {
        receivedInput.compactMap { if case .scroll(let scroll) = $0 { scroll } else { nil } }
    }
}

@MainActor
@Suite struct SessionInputTests {
    @Test func optionTabIsCommandTabIfSettingsSaysSo() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        func tabPressed() -> KeyModifiers? {
            model.keyDown(.leftOption, source: .hardware)
            model.keyDown(.tab, source: .hardware)
            model.keyUp(.tab, source: .hardware)
            model.keyUp(.leftOption, source: .hardware)
            return session.receivedInput.compactMap(\.key).last { $0.key == .tab }?.modifiers
        }
        #expect(tabPressed() == .leftOption)
        // Changed in Settings while the session is open.
        var preferences = SessionPreferences(defaults: fixture.defaults)
        preferences.optionTabIsCommandTab = true
        preferences.save(to: fixture.defaults)
        #expect(tabPressed() == .leftCommand)
        model.disconnect()
    }

    @Test func aHardwareKeyIsOneDownAndOneUpHoweverLongItIsHeld() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.keyDown(.a, characters: "a", charactersIgnoringModifiers: "a", source: .hardware)
        // The system repeats a held key; the remote machine must not see that.
        model.keyDown(.a, characters: "a", charactersIgnoringModifiers: "a", source: .hardware)
        model.keyDown(.a, characters: "a", charactersIgnoringModifiers: "a", source: .hardware)
        #expect(model.hasHeldKeys)
        model.keyUp(.a, source: .hardware)
        let keys = session.receivedInput.compactMap(\.key)
        #expect(keys.map(\.phase) == [.down, .up])
        #expect(keys.allSatisfy { $0.key == .a })
        #expect(!model.hasHeldKeys)
        model.keyUp(.a, source: .hardware)
        #expect(session.receivedInput.count == 2, "a stray key-up sends nothing")
        model.disconnect()
    }

    /// When the remote machine's pointer is moved there (its own mouse), this client's pointer,
    /// which trackpad-style touches move from where it is, goes on from that place.
    @Test func aPointerMovedAtTheRemoteMachineIsWhereThePointerGoesOnFrom() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        let display = try #require(session.layout.displays.first)
        let frame = display.frameInDesktop
        session.simulateRemotePointerMove(to: PixelPoint(x: Double(frame.x + 30), y: Double(frame.y + 20)))
        try await waitUntil { model.uiState.pointer == PixelPoint(x: 30, y: 20) }
        model.disconnect()
    }

    @Test func hardwareModifiersTravelAsKeysAndAsFlags() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.keyDown(.rightCommand, source: .hardware)
        model.keyDown(.c, characters: "c", charactersIgnoringModifiers: "c", source: .hardware)
        model.keyUp(.c, source: .hardware)
        model.keyUp(.rightCommand, source: .hardware)
        let keys = session.receivedInput.compactMap(\.key)
        #expect(keys.map(\.key) == [.rightCommand, .c, .c, .rightCommand])
        #expect(keys[1].modifiers == .rightCommand)
        #expect(keys[3].modifiers.isEmpty)
        model.disconnect()
    }

    @Test func aLatchedModifierAppliesToAHardwareKeyAndIsUsedUpByIt() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.tapModifier(.command)
        model.keyDown(.q, characters: "q", charactersIgnoringModifiers: "q", source: .hardware)
        #expect(model.uiState.modifiers.state(of: .command) == .oneShot, "still held while the key is down")
        model.keyUp(.q, source: .hardware)
        #expect(model.uiState.modifiers.isEmpty)
        let keys = session.receivedInput.compactMap(\.key)
        #expect(keys.map(\.key) == [.leftCommand, .q, .q, .leftCommand])
        #expect(keys[1].modifiers.hasCommand)
        model.disconnect()
    }

    @Test func theFunctionLayerWorksOnTheOnScreenKeyboard() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.tapModifier(.function)
        model.keyDown(.rightArrow)
        model.keyUp(.rightArrow)
        let keys = session.receivedInput.compactMap(\.key)
        #expect(keys.map(\.key) == [.end, .end])
        #expect(keys.allSatisfy { !$0.modifiers.contains(.function) })
        #expect(model.uiState.modifiers.isEmpty)
        model.disconnect()
    }

    @Test func resigningActiveReleasesHeldKeysAndMouseButtons() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.keyDown(.leftShift, source: .hardware)
        model.keyDown(.downArrow)
        model.pointerButtons(.primary, at: ViewPoint(x: 200, y: 150))
        model.sceneDidResignActive()
        #expect(!model.hasHeldKeys)
        let received = session.receivedInput
        #expect(received.last == .releaseAll)
        let downs = received.compactMap(\.key).filter { $0.phase == .down }.map(\.key)
        let ups = received.compactMap(\.key).filter { $0.phase == .up }.map(\.key)
        #expect(Set(downs.compactMap(\.self)) == Set(ups.compactMap(\.self)))
        #expect(received.compactMap(\.pointer).last?.buttons == [])
        model.disconnect()
    }

    @Test func aFlickOnATrackpadScrollsOnByItself() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let pan = PointerInterpreter.ScrollSource.pan(velocity: ViewVector(dx: 0, dy: -200))
        model.pointerScrolled(by: ViewVector(dx: 0, dy: -20), at: ViewPoint(x: 100, y: 75), phase: .began, source: pan)
        model.pointerScrolled(by: .zero, at: ViewPoint(x: 100, y: 75), phase: .ended, source: pan)
        let session = fixture.backend.sessions[0]
        try await waitUntil { session.receivedInput.contains { if case .scroll(let scroll) = $0 { scroll.momentumPhase == .ended } else { false } } }
        model.disconnect()
    }

    @Test func theMouseIsAnAbsolutePointerWithButtonsAndScroll() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        // 640×400 fitted into 400×300: scale 0.625, 25 pt of letterbox above.
        model.pointerMoved(to: ViewPoint(x: 100, y: 75))
        var pointer = try #require(session.receivedInput.compactMap(\.pointer).last)
        #expect(abs(pointer.position.x - 160) < 1 && abs(pointer.position.y - 80) < 1)
        #expect(pointer.buttons.isEmpty)
        #expect(abs(model.uiState.pointer.x - 160) < 1, "the locally drawn cursor follows")

        model.pointerButtons(.secondary, at: ViewPoint(x: 100, y: 75))
        model.pointerButtons([], at: ViewPoint(x: 100, y: 75))
        #expect(model.inputTally.secondaryClicks == 1)
        pointer = try #require(session.receivedInput.compactMap(\.pointer).last)
        #expect(pointer.buttons.isEmpty)

        model.pointerScrolled(by: ViewVector(dx: 0, dy: -20), at: ViewPoint(x: 100, y: 75), phase: .began)
        model.pointerScrolled(by: ViewVector(dx: 0, dy: -20), at: ViewPoint(x: 100, y: 75), phase: .changed)
        model.pointerScrolled(by: .zero, at: ViewPoint(x: 100, y: 75), phase: .ended)
        let scrolls = session.receivedInput.compactMap { event -> ScrollEvent? in
            if case .scroll(let scroll) = event { scroll } else { nil }
        }
        #expect(scrolls.first?.phase == .began)
        #expect(scrolls.last?.phase == .ended)
        #expect(scrolls.contains { $0.deltaY != 0 })
        model.disconnect()
    }

    @Test(arguments: [0, 5], [InputMode.touch, .trackpad])
    func aHardwarePinchMagnifiesTheRemoteAppWithOrWithoutATouchScreen(contacts: Int, mode: InputMode) async throws {
        var scenario = fastScenario()
        scenario.touchContacts = contacts
        let fixture = try Fixture([scenario])
        let model = try await fixture.connectedModel()
        model.setInputMode(mode)
        let session = fixture.backend.sessions[0]
        let before = model.uiState.viewport
        let point = ViewPoint(x: 100, y: 75)
        model.pointerMagnified(by: 1.5, at: point, phase: .began)
        model.pointerMagnified(by: 0.75, at: point, phase: .changed)
        model.pointerMagnified(by: 1, at: point, phase: .ended)
        let gestures = session.receivedInput.compactMap(\.gesture)
        #expect(gestures.map(\.kind) == [.magnify(0.5), .magnify(-0.25), .magnify(0)])
        #expect(gestures.map(\.phase) == [.began, .changed, .ended])
        #expect(gestures.allSatisfy { $0.position == PixelPoint(x: 160, y: 80) })
        #expect(session.receivedInput.compactMap(\.touch).isEmpty)
        #expect(model.uiState.viewport == before)
        model.disconnect()
    }

    @Test func losingFocusCancelsHardwareRotationAndIgnoresTheRestOfTheTurn() async throws {
        let fixture = try Fixture([fastScenario(.standard)])
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        let before = model.uiState.viewport
        let point = ViewPoint(x: 200, y: 150)
        model.pointerRotated(by: 0, at: point, phase: .began)
        model.pointerRotated(by: .pi / 2, at: point, phase: .changed)
        model.sceneDidResignActive()
        model.pointerRotated(by: .pi / 4, at: point, phase: .changed)
        model.pointerRotated(by: 0, at: point, phase: .ended)
        let gestures = session.receivedInput.compactMap(\.gesture)
        #expect(gestures.map(\.kind) == [.rotate(0), .rotate(-90), .rotate(0)])
        #expect(gestures.map(\.phase) == [.began, .changed, .cancelled])
        #expect(model.uiState.viewport == before)
        model.disconnect()
    }

    @Test func aHardwarePinchOverVNCZoomsTheView() async throws {
        let fixture = try Fixture([fastScenario(.genericVNC)])
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        let before = model.uiState.viewport.scale
        let count = session.receivedInput.count
        let point = ViewPoint(x: 200, y: 150)
        model.pointerRotated(by: .pi / 2, at: point, phase: .began)
        model.pointerRotated(by: 0, at: point, phase: .ended)
        #expect(model.uiState.viewport.scale == before)
        model.pointerMagnified(by: 1, at: point, phase: .began)
        model.pointerMagnified(by: 1.5, at: point, phase: .changed)
        model.pointerMagnified(by: 1, at: point, phase: .ended)
        #expect(model.uiState.viewport.scale > before)
        #expect(session.receivedInput.count == count, "zooming the view sends nothing")
        model.disconnect()
    }

    @Test func theGestureTimerCarriesAPhysicalTrackpadFlickUntilFocusIsLost() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        defer { model.disconnect() }
        let session = fixture.backend.sessions[0]
        let pan = PointerInterpreter.ScrollSource.pan(velocity: ViewVector(dx: 0, dy: -600))
        model.pointerScrolled(by: ViewVector(dx: 0, dy: -10), at: .zero, phase: .began, source: pan)
        model.pointerScrolled(by: .zero, at: .zero, phase: .ended, source: pan)
        try await waitUntil { session.scrolls.contains { $0.momentumPhase == .changed && $0.deltaY < 0 } }
        model.sceneDidResignActive()
        let events = session.scrolls
        #expect(events.prefix(3).map(\.phase) == [.began, .ended, .none])
        let begins = events.filter { $0.momentumPhase == .began }
        #expect(begins.count == 1)
        #expect((begins.first?.deltaY ?? 0) < 0)
        #expect(events.last?.momentumPhase == .cancelled)
        #expect(session.receivedInput.last == .releaseAll)
    }

    @Test func aNewTrackpadContactStopsAFlickWithoutStartingAnotherScroll() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        defer { model.disconnect() }
        let session = fixture.backend.sessions[0]
        let pan = PointerInterpreter.ScrollSource.pan(velocity: ViewVector(dx: 0, dy: -800))
        model.pointerScrolled(by: ViewVector(dx: 0, dy: -80), at: .zero, phase: .began, source: pan)
        model.pointerScrollMayBegin()
        model.pointerScrolled(by: .zero, at: .zero, phase: .ended, source: pan)
        try await waitUntil { session.scrolls.contains { $0.momentumPhase == .began } }
        model.pointerScrollMayBegin()
        model.pointerScrollMayBegin()
        let scrolls = session.scrolls.filter { $0.momentumPhase != .changed }
        #expect(scrolls.map(\.phase) == [.began, .ended, .none, .none])
        #expect(scrolls.map(\.momentumPhase) == [.none, .none, .began, .cancelled])
        #expect(scrolls.last?.deltaY == 0)
    }

    @Test func aPossiblePanLeavesNativeMomentumToEndItself() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        defer { model.disconnect() }
        let session = fixture.backend.sessions[0]
        for (phase, dy) in [(ScrollEvent.Phase.began, 4.0), (.changed, 2), (.ended, 0)] {
            model.pointerScrollMayBegin()
            model.pointerScrolled(by: ViewVector(dx: 0, dy: dy), at: .zero, phase: .none, source: .native(momentum: phase))
        }
        #expect(session.scrolls.map(\.momentumPhase) == [.began, .changed, .ended])
    }

    @Test(arguments: [TouchSample.Phase.began, .moved, .ended])
    func switchingBetweenOnScreenAndPhysicalTrackpadsStopsThePreviousScroll(lastTouch: TouchSample.Phase) async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        defer { model.disconnect() }
        model.setInputMode(.trackpad)
        let session = fixture.backend.sessions[0]
        func momentumBoundaries() -> [ScrollEvent.Phase] {
            session.scrolls.map(\.momentumPhase).filter { $0 != .none && $0 != .changed }
        }
        let start = fixture.clock.uptime
        func fingers(_ phase: TouchSample.Phase, _ y: Double, _ delay: Double) {
            model.handleTouches([1, 2].map { id in
                TouchSample(id: id, phase: phase, location: ViewPoint(x: Double(id * 50), y: y), timestamp: start + delay)
            }, on: .stage)
        }
        fingers(.began, 50, 0)
        if lastTouch != .began { fingers(.moved, 70, 0.02) }
        if lastTouch == .ended {
            fingers(.ended, 70, 0.03)
            try await waitUntil { momentumBoundaries() == [.began] }
        }
        let pan = PointerInterpreter.ScrollSource.pan(velocity: ViewVector(dx: 0, dy: -500))
        model.pointerScrolled(by: ViewVector(dx: 0, dy: -10), at: .zero, phase: .began, source: pan)
        if lastTouch == .moved {
            fingers(.ended, 70, 0.03)
            #expect(session.scrolls.map(\.phase) == [.began, .cancelled, .began])
            model.cancelGestures()
            return
        }
        model.pointerScrolled(by: .zero, at: .zero, phase: .ended, source: pan)
        try await waitUntil { momentumBoundaries().last == .began }
        if lastTouch == .began {
            fingers(.moved, 70, 0.05)
            fingers(.ended, 70, 0.06)
            try await waitUntil { momentumBoundaries().last == .began }
            model.cancelGestures()
        } else {
            fingers(.began, 50, 0.05)
        }
        #expect(momentumBoundaries() == [.began, .cancelled, .began, .cancelled])
    }

    @Test func thePencilClicksWhereItTouches() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        let point = ViewPoint(x: 200, y: 150)
        model.pencil(TouchSample(id: 0, phase: .began, location: point, timestamp: 1))
        model.pencil(TouchSample(id: 0, phase: .moved, location: ViewPoint(x: 220, y: 150), timestamp: 1.1))
        model.pencil(TouchSample(id: 0, phase: .ended, location: ViewPoint(x: 220, y: 150), timestamp: 1.2))
        let pointers = session.receivedInput.compactMap(\.pointer)
        #expect(pointers.first { $0.buttons == .primary } != nil)
        #expect(pointers.last?.buttons == [])
        #expect(model.inputTally.clicks == 1)
        model.disconnect()
    }

    @Test func pastePutsTheTextOnTheRemoteClipboardThenPressesCommandV() async throws {
        let fixture = try Fixture()
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.paste("from the phone")
        try await waitUntil { session.receivedInput.compactMap(\.key).contains { $0.key == .v && $0.phase == .up } }
        #expect(session.remoteClipboard.first?.text == "from the phone")
        let keys = session.receivedInput.compactMap(\.key)
        #expect(keys.first?.key == .leftCommand)
        #expect(keys.first { $0.key == .v }?.modifiers.hasCommand == true)
        model.disconnect()
    }

    @Test func anUnreliableNetworkFallsBackToStandardAndSaysWhy() async throws {
        var scenario = fastScenario()
        scenario.failure = (.startingMedia, .modeUnavailable(mode: .highPerformance, reason: .unreliableNetwork))
        let fixture = try Fixture([scenario], claimedModes: [.highPerformance, .standard])
        let model = try await fixture.connectedModel()
        #expect(model.info?.mode == .standard)
        #expect(model.banner?.kind == .fallback)
        #expect(model.banner?.title == "Connected in Standard Mode")
        #expect(model.banner?.message.contains("losing too much data") == true)
        model.disconnect()
    }

    @Test func scrollDirectionAndPointerSpeedComeFromTheSavedSettings() async throws {
        let fixture = try Fixture()
        var preferences = SessionPreferences()
        #expect(preferences.naturalScrolling && preferences.pointerSpeed == 1)
        preferences.naturalScrolling = false
        preferences.pointerSpeed = 9
        preferences.save(to: fixture.defaults)
        let stored = SessionPreferences(defaults: fixture.defaults)
        #expect(!stored.naturalScrolling)
        #expect(stored.pointerSpeed == 2, "out-of-range speeds are pulled back into range")

        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.pointerScrolled(by: ViewVector(dx: 0, dy: 10), at: ViewPoint(x: 100, y: 100), phase: .none)
        let scroll = session.receivedInput.compactMap { event -> ScrollEvent? in
            if case .scroll(let scroll) = event { scroll } else { nil }
        }.first
        #expect((scroll?.deltaY ?? 0) < 0, "with natural scrolling off the direction is reversed")
        // Closing the session keeps the input settings it did not change.
        model.setInputMode(.trackpad)
        model.disconnect()
        let after = SessionPreferences(defaults: fixture.defaults)
        #expect(after.inputMode == .trackpad && !after.naturalScrolling && after.pointerSpeed == 2)
    }

    @Test func aPaneLearnedAfterConnectingStillGetsItsFittedDisplay() async throws {
        var fixture = try Fixture()
        fixture.computer.display = .fitToDevice
        let model = fixture.makeModel()
        // The session starts before its screen exists, as it does when a computer is tapped.
        model.start()
        try await waitUntil { model.phase == .connected }
        model.stageLayoutChanged(size: CGSize(width: 402, height: 874), safeArea: .zero, deviceScale: 3)
        try await waitUntil { model.selectedDisplay?.pixelSize == PixelSize(width: 804, height: 1748) }
        #expect(model.selectedDisplay?.kind == .virtual)
        model.disconnect()
    }

    @Test func aStalledHighPerformanceSessionReconnectsInStandardAndSaysWhy() async throws {
        var stalling = fastScenario()
        stalling.disconnect = (.milliseconds(120), .mediaStalled(.lossy))
        let fixture = try Fixture([stalling, fastScenario()], claimedModes: [.highPerformance, .standard])
        // Only the end state is waited for: the first session stalls 120 ms after it connects,
        // which a loaded machine can miss.
        let model = try await fixture.startedModel { $0.phase == .connected && $0.info?.mode == .standard }
        #expect(fixture.backend.sessions.first?.info.mode == .highPerformance)
        #expect(model.banner?.title == "Reconnected in Standard Mode")
        #expect(model.banner?.message.contains("losing too much data") == true)
        #expect(fixture.backend.attempts == 2, "no second attempt at High Performance")
        model.disconnect()
    }

    @Test func aPhoneHeldUprightGetsAPortraitDisplayThatFillsItsPane() async throws {
        var fixture = try Fixture()
        fixture.computer.display = .fitToDevice
        let model = fixture.makeModel()
        model.stageLayoutChanged(size: CGSize(width: 402, height: 874), safeArea: .zero, deviceScale: 3)
        model.start()
        try await waitUntil { model.phase == .connected }
        let display = try #require(model.selectedDisplay)
        #expect(display.kind == .virtual)
        #expect(display.pixelSize == PixelSize(width: 804, height: 1748))
        #expect(abs(model.uiState.viewport.contentFrame.width - 402) < 1, "fitted, it fills the pane")
        #expect(abs(model.uiState.viewport.contentFrame.height - 874) < 1)

        // A bar's worth of change is not worth a resize…
        model.stageLayoutChanged(size: CGSize(width: 402, height: 874), safeArea: ViewInsets(bottom: 50), deviceScale: 3)
        try await Task.sleep(for: .milliseconds(700))
        #expect(model.selectedDisplay?.pixelSize == PixelSize(width: 804, height: 1748))
        // …turning the device is. On its side the phone has a shape the Mac makes at Retina: its
        // own pixels at 2x.
        model.stageLayoutChanged(size: CGSize(width: 874, height: 402), safeArea: .zero, deviceScale: 3)
        try await waitUntil { model.selectedDisplay?.pixelSize == PixelSize(width: 2624, height: 1208) }
        #expect(model.selectedDisplay?.scale == 2)
        model.disconnect()
    }
}

/// Touch mode on a remote machine that takes touches: fingers go to it as they are, and nothing
/// here turns them into clicks.
@MainActor
@Suite struct DirectTouchInputTests {
    private static func fixture(touchContacts: Int) throws -> Fixture {
        var scenario = fastScenario()
        scenario.touchContacts = touchContacts
        return try Fixture([scenario])
    }

    private static func touch(_ model: SessionModel, _ id: Int, _ phase: TouchSample.Phase, _ x: Double, _ y: Double) {
        model.handleTouches([TouchSample(id: id, phase: phase, location: ViewPoint(x: x, y: y), timestamp: 0)], on: .stage)
    }

    @Test func aTapIsAFingerOnTheRemoteScreenNotAClick() async throws {
        let fixture = try Self.fixture(touchContacts: 5)
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        #expect(model.features.touch == TouchInput(maximumContacts: 5))
        #expect(model.uiState.inputMode == .touch)
        Self.touch(model, 1, .began, 100, 100)
        Self.touch(model, 2, .began, 120, 100)
        Self.touch(model, 1, .ended, 100, 100)
        Self.touch(model, 2, .ended, 120, 100)
        let touches: [TouchEvent] = session.receivedInput.compactMap(\.touch)
        let phases: [[TouchEvent.Contact.Phase]] = touches.map { $0.contacts.map(\.phase) }
        #expect(phases == [[.touching], [.touching, .touching], [.lifted, .touching], [.lifted]])
        #expect(touches.map { $0.contacts.map(\.id) } == [[0], [0, 1], [0, 1], [1]])
        #expect(session.receivedInput.compactMap(\.pointer).isEmpty)
        #expect(model.inputTally.touches == 2)
        #expect(model.inputTally.clicks == 0)
        model.disconnect()
    }

    @Test func trackpadModeAndAMachineWithoutTouchesKeepPointerInput() async throws {
        let fixture = try Self.fixture(touchContacts: 5)
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        model.setInputMode(.trackpad)
        Self.touch(model, 1, .began, 100, 100)
        Self.touch(model, 1, .ended, 100, 100)
        try await waitUntil { !session.receivedInput.compactMap(\.pointer).isEmpty }
        #expect(session.receivedInput.compactMap(\.touch).isEmpty)
        model.disconnect()

        let plainFixture = try Self.fixture(touchContacts: 0)
        let plain = try await plainFixture.connectedModel()
        let plainSession = plainFixture.backend.sessions[0]
        #expect(plain.features.touch == nil)
        Self.touch(plain, 1, .began, 100, 100)
        Self.touch(plain, 1, .ended, 100, 100)
        #expect(plainSession.receivedInput.compactMap(\.pointer).contains { $0.buttons == .primary })
        #expect(plainSession.receivedInput.compactMap(\.touch).isEmpty)
        plain.disconnect()
    }

    /// Switching to the trackpad with a finger down lets the finger go on the remote machine.
    @Test func changingModeWithAFingerDownCancelsIt() async throws {
        let fixture = try Self.fixture(touchContacts: 5)
        let model = try await fixture.connectedModel()
        let session = fixture.backend.sessions[0]
        Self.touch(model, 1, .began, 100, 100)
        model.setInputMode(.trackpad)
        let last: [TouchEvent.Contact.Phase]? = session.receivedInput.compactMap(\.touch).last?.contacts.map(\.phase)
        #expect(last == [.cancelled])
        model.disconnect()
    }
}

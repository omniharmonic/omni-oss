import Foundation
import XCTest
@testable import OmniCore

@MainActor final class AppLockTests: XCTestCase {
    func testAnEnabledLockStartsClosedAndOnlyAuthenticationOpensIt() async {
        let key = "omni.lock-test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        let denied = AppLock(preferenceKey: key, authentication: { _ in false })
        XCTAssertTrue(denied.locked)
        await denied.unlock()
        XCTAssertTrue(denied.locked)
        await denied.setEnabled(false)
        XCTAssertTrue(denied.enabled)
        let accepted = AppLock(preferenceKey: key, authentication: { _ in true })
        await accepted.unlock()
        XCTAssertFalse(accepted.locked)
        accepted.lock()
        XCTAssertTrue(accepted.locked)
        await accepted.setEnabled(false)
        XCTAssertFalse(accepted.enabled)
        XCTAssertFalse(accepted.locked)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key))
    }

    func testOptInRequiresAuthenticationAndSurvivesRelaunch() async {
        let key = "omni.lock-test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let lock = AppLock(preferenceKey: key, authentication: { _ in true })
        XCTAssertFalse(lock.enabled)
        await lock.setEnabled(true)
        XCTAssertTrue(lock.enabled)
        XCTAssertFalse(lock.locked)
        XCTAssertTrue(AppLock(preferenceKey: key).locked)
    }
    func testBackgroundInvalidatesInFlightUnlockAndPreferenceChanges() async {
        let key = "omni.lock-test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        var completion: CheckedContinuation<Bool, Never>?
        let lock = AppLock(preferenceKey: key, authentication: { _ in
            await withCheckedContinuation { completion = $0 }
        })
        let unlock = Task { await lock.unlock() }
        while completion == nil { await Task.yield() }
        lock.lock()
        completion?.resume(returning: true)
        await unlock.value
        XCTAssertTrue(lock.locked)
        completion = nil
        let disable = Task { await lock.setEnabled(false) }
        while completion == nil { await Task.yield() }
        lock.lock()
        completion?.resume(returning: true)
        await disable.value
        XCTAssertTrue(lock.enabled)
        XCTAssertTrue(lock.locked)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key))
    }

    /// Face ID starts by itself at launch and after coming back, but only once per arming: a
    /// cancelled prompt is not shown again until the Unlock button or another trip away.
    func testTheAutomaticPromptRunsOncePerArmingAndNeverLoops() async {
        let key = "omni.lock-test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        UserDefaults.standard.set(true, forKey: key)
        var asked = 0
        var answer = false
        let lock = AppLock(preferenceKey: key, authentication: { _ in asked += 1; return answer })
        XCTAssertTrue(lock.automaticPromptArmed, "a cold launch asks by itself")
        await lock.unlockAutomatically()
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(lock.locked, "cancelled: still locked")
        XCTAssertFalse(lock.automaticPromptArmed)
        await lock.unlockAutomatically()
        await lock.unlockAutomatically()
        XCTAssertEqual(asked, 1, "the scene becoming active again after the prompt does not ask again")
        // The prompt's own focus change right after it closed does not re-arm (the Mac sheet).
        lock.lock()
        XCTAssertFalse(lock.automaticPromptArmed)
        await lock.unlockAutomatically()
        XCTAssertEqual(asked, 1)
        // The button still asks.
        answer = true
        await lock.unlock()
        XCTAssertEqual(asked, 2)
        XCTAssertFalse(lock.locked)
        // Leaving and coming back (after the prompt has settled) arms it again.
        try? await Task.sleep(for: AppLock.promptSettleTime + .milliseconds(100))
        lock.lock()
        XCTAssertTrue(lock.locked)
        XCTAssertTrue(lock.automaticPromptArmed)
        await lock.unlockAutomatically()
        XCTAssertEqual(asked, 3)
        XCTAssertFalse(lock.locked)
        await lock.unlockAutomatically()
        XCTAssertEqual(asked, 3, "already open: nothing to ask")
    }

    func testNoAutomaticPromptWhenTheLockIsOff() async {
        let key = "omni.lock-test.\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        var asked = 0
        let lock = AppLock(preferenceKey: key, authentication: { _ in asked += 1; return true })
        XCTAssertFalse(lock.automaticPromptArmed)
        lock.lock()
        await lock.unlockAutomatically()
        XCTAssertEqual(asked, 0)
        XCTAssertFalse(lock.locked)
    }
}

import AppKit
import CoreAudio
import CoreGraphics
// [2026-08-26] **전원 상수는 `IOKit.ps` 에 있다.** 애플의 `IOKit` 우산 헤더는 `ps/` 를 포함하지
// 않아서 `import IOKit` 만으로는 `kIOPMBatteryPowerKey` 가 안 보인다. 반면 리눅스 심은 서브모듈이
// 없는 단일 모듈(`linux-shim/iokit.swift`)이라 `import IOKit.ps` 가 없다. 그래서 조건부로 받는다 —
// 쓰는 심볼은 양쪽이 같으므로 이 분기 아래로는 코드가 갈리지 않는다.
#if canImport(IOKit.ps)
import IOKit.ps
#else
import IOKit
#endif
import WaplePolicy

// MARK: - 재생정책 관측자 (stage 2b)
//
// `PlaybackConditions` 의 여섯 축을 실제 시스템 상태로 채운다. 층을 둘로 나눈다:
//
//   · **순수 판정** — 원시 입력(문자열·마스크·불리언)을 받아 답을 낸다. 테스트 대상이다.
//   · **플랫폼 리더** — 그 원시 입력을 실제로 긁어 온다. 얇게 유지한다.
//
// 리더 쪽은 **이 컨테이너에서 동작을 검증할 수 없다.** 리눅스 심(`linux-shim/iokit.swift` ·
// `coreaudio.swift`)은 값이 전부 가짜라 항상 "AC 전원 · 무음" 을 낸다고 각 머리말에 적혀 있고,
// macOS CI 러너도 배터리가 없고 데스크탑이 없다. 그래서 **리더가 검증받는 것은 타입뿐**이고,
// 실제 판정이 맞는지는 사람이 실기에서 봐야 한다. 그 사실을 여기 적어 두는 것이
// "관측자를 붙였으니 동작한다" 는 오해를 막는 유일한 방법이다.

// MARK: 전원

enum PowerSourceObserver {
    /// 순수. WE 의 `playbackonbattery` 가 보는 것과 같은 판정이다 —
    /// 평가기 `0x14006d28c–0x14006d296` 이 읽는 플래그 `0x1404e52e4` bit4.
    ///
    /// **UPS 는 배터리로 치지 않는다.** 애플은 `kIOPMUPSPowerKey` 를 따로 돌려주는데,
    /// UPS 는 "곧 꺼진다" 가 아니라 "정전 대비" 라서 벽지를 멈출 이유가 다르다.
    /// 확신이 없으므로 **배터리만 true** 로 좁힌다 — 넓히려면 실기 근거를 먼저 만들 것.
    static func isOnBattery(providingPowerSourceType: String?) -> Bool {
        providingPowerSourceType == kIOPMBatteryPowerKey
    }

    /// 플랫폼 리더. `nil` 스냅샷은 애플에서 "시스템 전체를 보고 답하라" 는 뜻이라
    /// `IOPSCopyPowerSourcesInfo()` 를 따로 뜨지 않는다(뜨면 해제 책임만 생긴다).
    static func currentPowerSourceType() -> String? {
        guard let t = IOPSGetProvidingPowerSourceType(nil) else { return nil }
        return t.takeUnretainedValue() as String
    }

    static func isOnBattery() -> Bool { isOnBattery(providingPowerSourceType: currentPowerSourceType()) }
}

// MARK: 오디오

enum SystemAudioObserver {
    /// Core Audio process evidence distinguishes a simultaneous player from Waple itself.
    /// Keep the earlier device-only estimate if the process view is unavailable or incomplete.
    static func isOtherAppPlaying(deviceRunningSomewhere: Bool, weArePlayingAudio: Bool,
                                  otherProcessOutput: () -> Bool? = { nil }) -> Bool {
        guard deviceRunningSomewhere else { return false }
        return otherProcessOutput() ?? !weArePlayingAudio
    }

    static func otherProcessOutput(hasLocalWebAudio: Bool) -> Bool? {
        #if os(macOS)
        guard #available(macOS 14.2, *) else { return nil }
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let device = value(system, kAudioHardwarePropertyDefaultOutputDevice), device != 0,
              let processes = objects(system, kAudioHardwarePropertyProcessObjectList),
              !processes.isEmpty else { return nil }
        var complete = true
        for process in processes {
            guard let running = value(process, kAudioProcessPropertyIsRunningOutput) else {
                complete = false
                continue
            }
            guard running != 0 else { continue }
            guard let pid = value(process, kAudioProcessPropertyPID), pid > 0 else {
                complete = false
                continue
            }
            guard pid != UInt32(bitPattern: ProcessInfo.processInfo.processIdentifier) else { continue }
            guard let devices = objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
            else { complete = false; continue }
            guard devices.contains(device) else { continue }
            // WebKit may render media in a helper process. Do not count a potentially shared
            // helper as an independent application while one of our pages is audible.
            if hasLocalWebAudio {
                guard let bundle = bundleID(process) else { complete = false; continue }
                if bundle.hasPrefix("com.apple.WebKit.") || bundle == Bundle.main.bundleIdentifier { continue }
            }
            return true
        }
        return complete ? false : nil
        #else
        return nil
        #endif
    }

    #if os(macOS)
    private static func value(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
        var result: UInt32 = 0
        guard var bytes = UInt32(exactly: MemoryLayout.size(ofValue: result)) else { return nil }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &bytes, &result) == noErr,
              bytes == MemoryLayout<UInt32>.size else { return nil }
        return result
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        let stride = MemoryLayout<AudioObjectID>.stride
        var bytes: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &bytes) == noErr,
              let capacityBytes = Int(exactly: bytes), capacityBytes > 0,
              capacityBytes % stride == 0, capacityBytes / stride <= 65_536 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: capacityBytes / stride)
        let success = ids.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return false }
            return AudioObjectGetPropertyData(object, &address, 0, nil, &bytes, base) == noErr
        }
        guard success, let returnedBytes = Int(exactly: bytes),
              returnedBytes % stride == 0, returnedBytes <= capacityBytes else { return nil }
        return Array(ids.prefix(returnedBytes / stride))
    }

    @available(macOS 14.2, *)
    private static func bundleID(_ process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result: Unmanaged<CFString>?
        guard var bytes = UInt32(exactly: MemoryLayout.size(ofValue: result)) else { return nil }
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &bytes, &result) == noErr,
              let result else { return nil }
        return result.takeRetainedValue() as String
    }
    #endif

    /// 플랫폼 리더 — 기본 출력 장치가 누군가에게 물려 있는가.
    /// 실패(장치 없음·권한 없음)는 **false** 로 떨어뜨린다. 관측 실패로 벽지를 멈추는 것보다
    /// 관측 실패로 계속 재생하는 쪽이 무회귀에 가깝다.
    static func defaultOutputDeviceIsRunning() -> Bool {
        var deviceID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        // `kAudioObjectSystemObject` 는 `Int32` 라 `AudioObjectID`(UInt32)로 접어야 한다.
        // 값이 1 인 컴파일 타임 상수라 변환이 안전하고, `AudioObjectID(` 는 좁힘 센서스의
        // 패턴(`U?Int…(`)에 걸리지 않는다.
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size, &deviceID) == 0,
              deviceID != 0 else { return false }

        var running: UInt32 = 0
        var runningSize = UInt32(MemoryLayout<UInt32>.size)
        var runningAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(deviceID, &runningAddr, 0, nil, &runningSize, &running) == 0 else {
            return false
        }
        return running != 0
    }
}

// MARK: - 조건 조립 (순수)

enum PlaybackConditionsBuilder {
    /// 관측 결과를 `PlaybackConditions` 로 접는다. **여기에는 I/O 가 없다** — 그래서 조건
    /// 조립 규칙(마스크 계산·화면 수 → allMonitorsMask)이 전부 테스트된다.
    ///
    /// The app supplies its selected display layout; default remains per-monitor
    /// for callers that do not span or clone wallpaper content.
    static func make(windows: [DesktopVisibilityMonitor.WindowSnapshot],
                     frontmostProcessId: Int?,
                     currentProcessId: Int,
                     screenFrames: [CGRect],
                     visibleFrames: [CGRect],
                     displayAsleep: Bool,
                     onBattery: Bool,
                     audioPlaying: Bool,
                     resourcePressure: Bool = false,
                     layout: MonitorLayout = .perMonitor) -> PlaybackConditions {
        PlaybackConditions(
            layout: layout,
            allMonitorsMask: PlaybackMasks.allMonitors(count: screenFrames.count),
            unfocusedMask: PlaybackMasks.unfocused(windows: windows,
                                                   frontmostProcessId: frontmostProcessId,
                                                   currentProcessId: currentProcessId,
                                                   screenFrames: screenFrames),
            maximizedMask: PlaybackMasks.maximized(windows: windows,
                                                   currentProcessId: currentProcessId,
                                                   visibleFrames: visibleFrames),
            fullscreenMask: PlaybackMasks.fullscreen(windows: windows,
                                                     currentProcessId: currentProcessId,
                                                     screenFrames: screenFrames),
            audioPlaying: audioPlaying,
            displayAsleep: displayAsleep,
            onBattery: onBattery,
            vramPressure: resourcePressure)
        // resourcePressure is the macOS system memory warning latch, not a
        // fabricated sample of Windows adapter VRAM. The raw WE model is retained.
        // `external*Request`·`forcePauseAll` 도 같다 — 트레이/IPC 가 붙을 때 함께 본다.
    }
}

/// macOS reports system pressure, not Windows adapter VRAM counters. Wait for
/// a normal event before restoring resources; our own release must not reset it.
@MainActor
final class ResourcePressureObserver {
    private var source: DispatchSourceMemoryPressure?
    private(set) var isPressured = false
    var onChange: (() -> Void)?

    func start() {
        guard source == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: .all, queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let source else { return }
            MainActor.assumeIsolated { self?.accept(source.data) }
        }
        self.source = source
        source.resume()
    }

    func accept(_ event: DispatchSource.MemoryPressureEvent) {
        let next: Bool
        if !event.intersection([.warning, .critical]).isEmpty { next = true }
        else if event.contains(.normal) { next = false }
        else { return }
        guard next != isPressured else { return }
        isPressured = next
        onChange?()
    }

    deinit { source?.cancel() }
}

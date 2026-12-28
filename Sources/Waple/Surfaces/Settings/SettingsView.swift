import SwiftUI
import AppKit
import WaplePolicy
import WapleRender
import WapleCore

/// 설정 창 — 트레이에 흩어져 있던 설정을 grouped Form 으로 통합(SP5′).
/// 시각은 전부 시스템: grouped Form·시맨틱 컬러·SF Symbols. 치수는 Metrics.settingsSize 만.
struct SettingsView: View {
    /// 창을 어디까지 줄일 수 있는가. `Metrics` 는 Phase 0 이후 동결이라 여기 산다.
    ///
    /// 2026-08-17(Unit E): `.resizable` 이 붙어 **실제로 바닥으로 쓰이기 시작했다** —
    /// `AppDelegate.openSettings` 가 `contentMinSize` 에 이 값을 넣는다. 그래서 `private`
    /// 를 뗐다. 종전 주석("오늘은 창이 리사이즈 불가라 이 값이 드러나지 않는다")은 더 이상
    /// 사실이 아니라 여기서 정정한다.
    static let minHeight: CGFloat = 420

    @ObservedObject var vm: SettingsViewModel

    /// ## 왜 높이를 프레임에 박지 않나 — 마지막 섹션이 접혀 있었다
    ///
    /// 섹션이 늘면서 콘텐츠가 약 953pt 가 됐는데 창 안쪽은 820pt 다. 그래서 마지막
    /// `에셋·도구` 가 첫 화면에서 반쯤 잘린 채로 보인다(청사진 §9.2).
    /// **[정정 r4-08]** 종전 이 문단은 "6개" 라고 못 박았는데 아래 `body` 의 섹션은 **7개**다
    /// (playback · playbackPolicy · playlist · video · system · desktopSync · assets).
    /// 953pt 는 6개 시절의 실측이므로 지금 값은 더 크다 — 아래 결론(고정 높이를 걷어낸다)은
    /// 섹션 수와 무관하게 유효하다. 섹션을 더 넣더라도 이 수를 다시 세어 적지 마라, 세지 말고
    /// **`body` 를 보라**.
    ///
    /// **먼저 청사진의 전제 하나를 정정한다 — 그 섹션은 도달 불가가 아니었다.** 스크롤바를
    /// 항상 보이게 켜고 찍어 보면 종전 빌드에도 스크롤 트랙이 있고, 썸이 트랙의 약 86% 를
    /// 차지한다(= 820/953). grouped `Form` 이 스스로 스크롤한다는 뜻이다. 그러니 문제는
    /// "꺼낼 수 없다" 가 아니라 "창을 키워서 한눈에 볼 수 없다" 다.
    ///
    /// **그리고 창 크기는 이 뷰가 정하지 못한다.** `AppDelegate` 가 창을 만들 때
    /// `setContentSize` 로 560×820 을 못 박는다. 이상 높이를 1000 으로 바꿔 띄워 봐도
    /// 창은 그대로 560×848(=820+타이틀바) 이었다.
    ///
    /// 그렇다면 여기서 할 수 있는 일은 하나다 — **창 쪽이 고쳐질 때 뷰가 발목을 잡지 않게
    /// 하는 것.** 종전의 고정 높이가 정확히 그 발목이었다. 창에 `.resizable` 을 주고 콘텐츠
    /// 높이를 1000 으로 올려 양쪽을 비교해 봤다(임시 패치, 되돌림):
    ///
    /// - 고정 높이를 그대로 둔 뷰 → 창이 **560×848 로 되돌아간다.** 뷰의 경직된 요구가
    ///   창이 요청한 크기를 이긴다. 즉 창만 고쳐서는 아무 것도 달라지지 않는다.
    /// - 고정 높이를 걷어낸 뷰 → 창이 **560×1028** 로 열리고 (그 시점의) 섹션이 전부 보인다.
    ///
    /// 그래서 높이는 최소·이상·최대로만 말한다. 이상값을 비워 두면 이번엔 반대로 콘텐츠
    /// 전체 높이가 위로 전파돼 작은 화면에서 창이 화면 밖까지 자란다 — 디스플레이 시트가
    /// 가로로 겪은 것과 같은 기전이라 이상값을 명시해 둔다.
    ///
    /// `Form` 을 `ScrollView` 로 한 겹 더 감싸는 안은 **버렸다.** 감싼 빌드와 안 감싼 빌드의
    /// 스크롤바 썸 기하가 픽셀 단위로 같았고(이미 스크롤되니 당연하다), 창이 콘텐츠보다
    /// 커졌을 때 폼 배경이 따라 늘지 않아 아래가 빈 판으로 남는 단점만 남는다.
    ///
    /// 남은 절반은 `AppDelegate` 소유다. **[정정 r3-M22] 그중 스타일마스크는 이미 됐다** —
    /// 설정 창 `styleMask` 에 `.resizable` 이 들어가 있다. 남은 것은 `setContentSize` 로
    /// 초기 크기를 못 박는 부분뿐이고, 그건 이상 높이라 잘림을 만들지 않는다.
    var body: some View {
        Form {
            playbackSection
            colorGradingSection
            playbackPolicySection
            wallpaperPolicySection
            audioInputSection
            playlistSection
            transitionSection
            videoSection
            systemSection
            desktopSyncSection
            assetsSection
        }
        .formStyle(.grouped)
        .frame(width: Metrics.settingsSize.width)
        .frame(minHeight: Self.minHeight,
               idealHeight: Metrics.settingsSize.height,
               maxHeight: .infinity)
        .onAppear { vm.refresh() }
    }

    private var playbackSection: some View {
        Section {
            Picker("디스플레이 배치", selection: Binding(get: { vm.monitorLayout },
                set: { vm.setMonitorLayout($0) })) {
                Text("화면마다 다른 배경").tag(MonitorLayout.perMonitor)
                Text("하나의 배경을 모든 화면에 늘이기").tag(MonitorLayout.stretch)
                Text("모든 화면에 같은 배경 복제").tag(MonitorLayout.clone)
            }
            Picker("화면 맞춤", selection: Binding(get: { vm.fitMode }, set: { vm.setFit($0) })) {
                ForEach(FitMode.allCases, id: \.self) { Self.fitLabel($0).tag($0) }
            }
            Picker("가려지면 일시정지",
                   selection: Binding(get: { vm.occlusionRaw }, set: { vm.setOcclusion($0) })) {
                ForEach(SettingsPresentation.occlusionOptions, id: \.raw) { Text($0.label).tag($0.raw) }
            }
            Picker("프레임 상한", selection: Binding(get: { vm.maxFPS }, set: { vm.setMaxFPS($0) })) {
                ForEach(SceneFPSCap.allCases, id: \.self) { Self.fpsLabel($0).tag($0) }
            }
            Toggle("배경 소리 출력", isOn: Binding(get: { vm.videoOutputEnabled },
                set: { vm.setVideoOutputEnabled($0) }))
            Toggle("창이 닫혀 있을 때 시스템 알림", isOn: Binding(get: { vm.notificationsEnabled },
                set: { vm.setSystemNotices($0) }))
        } header: {
            Text("배경 재생")
        } footer: {
            Text("가림 설정은 다른 창이 화면을 덮은 비율을 기준으로 합니다. 이 옵션을 꺼도 macOS가 배경 창을 숨기면 렌더링이 멈출 수 있습니다.")
                .font(Typography.caption).foregroundStyle(.secondary)
            Text("프레임 상한은 장면(씬) 배경에만 적용됩니다 — 동영상·웹 배경은 자체 페이싱을 씁니다.")
                .font(Typography.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - WE 재생정책 (stage 3④)

    /// 여섯 축의 자동 정지 규칙. **stage 2 가 만든 정책 엔진의 첫 조작면이다** —
    /// 그전까지 `GlobalPlaybackSettings` 는 UserDefaults 키만 있고 그것을 쓰는 화면이 없어서
    /// WE 기본값이 사용자가 끌 수 없는 동작이었다.
    ///
    /// 축별 선택지는 `PlaybackTrigger.allowedActions(multiMonitor:)` 가 정한다 — WE 의 UI
    /// 빌더에서 그대로 옮긴 표라 여기서 다시 정하지 않는다(축마다 `mute`/`stop`/`pauseall`
    /// 허용 여부가 다르다).
    private var colorGradingSection: some View {
        Section {
            Toggle("색 조정", isOn: Binding(get: { vm.colorGrading.enabled },
                set: { value in vm.updateColorGrading { $0.enabled = value } }))
            if vm.colorGrading.enabled {
                colorSlider(Text("밝기"), \.brightness)
                colorSlider(Text("대비"), \.contrast)
                colorSlider(Text("채도"), \.saturation)
                colorSlider(Text("색조"), \.hue, range: -0.5...0.5, degrees: true)
            }
            Picker("색상표 (3D LUT)", selection: Binding(get: { vm.colorGrading.lutName ?? "" },
                set: { name in vm.updateColorGrading { $0.lutName = name.isEmpty ? nil : name } })) {
                Text("없음").tag("")
                ForEach(vm.availableLUTs, id: \.self) { name in Text(verbatim: name).tag(name) }
                if let name = vm.colorGrading.lutName, !vm.availableLUTs.contains(name) {
                    Text("사용할 수 없는 색상표").tag(name).disabled(true)
                }
            }
            if vm.colorGrading.lutName != nil { colorSlider(Text("색상표 강도"), \.lutAmount, range: 0...1) }
            Button("색 보정 초기화") { vm.updateColorGrading { $0 = SceneColorGradingSettings() } }
                .disabled(vm.colorGrading == SceneColorGradingSettings())
        } header: {
            Text("장면 색 보정")
        } footer: {
            Text("모든 장면에 적용합니다. 색상표는 각 장면이나 공유 에셋의 materials/lut 폴더에 있는 3D TEX 파일을 사용합니다.")
                .font(Typography.caption).foregroundStyle(.secondary)
        }
    }

    private func colorSlider(_ title: Text, _ key: WritableKeyPath<SceneColorGradingSettings, Float>,
                             range: ClosedRange<Float> = 0...2, degrees: Bool = false) -> some View {
        let value = vm.colorGrading[keyPath: key]
        return HStack {
            Slider(value: Binding(get: { vm.colorGrading[keyPath: key] },
                set: { newValue in vm.updateColorGrading { $0[keyPath: key] = newValue } }),
                in: range, step: 0.01) { title }
            Text(verbatim: String(format: degrees ? "%.0f°" : "%.0f%%", value * (degrees ? 360 : 100)))
                .font(Typography.metricBody).frame(minWidth: 50, alignment: .trailing)
        }
    }

    private var playbackPolicySection: some View {
        Section {
            ForEach(PlaybackTrigger.allCases, id: \.self) { trigger in
                Picker(selection: Binding(get: { vm.playbackPolicy[trigger] },
                                          set: { vm.setPlaybackAction($0, for: trigger) })) {
                    ForEach(vm.playbackOptions(for: trigger), id: \.self) {
                        Self.playbackActionLabel($0).tag($0)
                    }
                } label: {
                    Self.playbackTriggerLabel(trigger)
                }
            }
            Button("Wallpaper Engine 기본값으로 되돌리기") { vm.resetPlaybackPolicy() }
            Toggle("메모리 압박 시 자원 해제", isOn: Binding(
                get: { vm.playbackPolicy.pauseVRAM }, set: { vm.setResourcePressureEnabled($0) }))
            Toggle("화면 잠금이나 사용자 전환 중 일시정지", isOn: Binding(
                get: { vm.pauseWhenLocked }, set: { vm.setPauseWhenLocked($0) }))
            Toggle("같은 로그인 세션의 앱에서 재생 제어 허용", isOn: Binding(
                get: { vm.allowsPlaybackRequests }, set: { vm.setAllowsPlaybackRequests($0) }))
            if vm.allowsPlaybackRequests {
                Text("다른 앱에서 일시정지, 중지, 음소거를 요청할 수 있습니다. 이 옵션을 끄면 외부 요청을 모두 해제합니다.")
                    .font(Typography.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("자동 정지 규칙")
        } footer: {
            // **축소를 화면에서 말한다.** `중지` 는 저장 값도 동작 의미도 WE 와 같게 두되
            // (`RenderPauseComposition.stopIsReducedToPause`), 지금 메모리를 놓지 않는다는
            // 사실을 숨기지 않는다 — 조용히 다르게 동작하는 것이 이 리포가 막으려는 실패다.
            // 리터럴 하나로 둔다 — `"a" + "b"` 는 `Text(String)`(비현지화 오버로드)로 해석돼
            // 영어 시스템에서도 한국어로 남고 커버리지 오라클도 뒤쪽 조각을 못 본다(§5.0).
            Text("‘중지’ 는 배경의 자원을 해제하고 조건이 풀리면 다시 불러옵니다. 메모리 압박은 macOS의 시스템 경고를 따릅니다. ‘음소거’ 는 배경 자체의 소리만 끕니다(웹 배경이 Web Audio 로 직접 합성하는 소리는 제외).")
                .font(Typography.caption).foregroundStyle(.secondary)
        }
    }

    private var audioInputSection: some View {
        Section {
            Stepper(value: Binding(get: { vm.audioInputVolume },
                set: { vm.setAudioInputVolume($0) }), in: 0...200) {
                HStack { Text("입력 감도"); Spacer(); Text(String(vm.audioInputVolume)) }
            }
            Slider(value: Binding(get: { Double(vm.audioInputThreshold) },
                set: { vm.setAudioInputThreshold(Float($0)) }), in: 0...10, step: 0.1) {
                HStack {
                    Text("무음 임계값")
                    Spacer()
                    Text(vm.audioInputThreshold, format: .number.precision(.fractionLength(1)))
                }
            }
            Button("오디오 입력 기본값으로 재설정") {
                vm.setAudioInputVolume(50)
                vm.setAudioInputThreshold(0)
            }
            Button("오디오 캡처 다시 시도") { vm.onRetryAudioCapture() }
        } header: { Text("오디오 입력") }
    }

    @ViewBuilder private var wallpaperPolicySection: some View {
        if let target = vm.wallpaperPolicyEntry {
            Section {
                Text(target.title).font(Typography.bodyEmphasis)
                ForEach(PlaybackTrigger.allCases, id: \.self) { trigger in
                    Picker(selection: Binding(get: { vm.wallpaperPolicyOverride(for: trigger) },
                        set: { vm.setWallpaperPolicyOverride($0, for: trigger) })) {
                        Text("배경의 기본 규칙 따르기").tag("")
                        ForEach(vm.playbackOptions(for: trigger), id: \.self) { action in
                            Self.playbackActionLabel(action).tag(action.weConfigValue)
                        }
                    } label: { Self.playbackTriggerLabel(trigger) }
                }
            } header: { Text("선택한 배경의 자동 정지 규칙") }
        }
    }

    private static func playbackTriggerLabel(_ trigger: PlaybackTrigger) -> Text {
        switch trigger {
        case .focus: return Text("다른 앱이 활성화될 때")
        case .maximized: return Text("다른 앱이 최대화될 때")
        case .fullscreen: return Text("다른 앱이 전체화면일 때")
        case .audio: return Text("다른 앱이 소리를 낼 때")
        case .displaySleep: return Text("디스플레이 절전 중")
        case .battery: return Text("배터리로 구동 중")
        }
    }

    private static func playbackActionLabel(_ action: PlaybackAction) -> Text {
        switch action {
        case .run: return Text("계속 재생")
        case .mute: return Text("음소거")
        case .pause: return Text("해당 화면 일시정지")
        case .pauseAll: return Text("모든 화면 일시정지")
        case .stop: return Text("중지")
        }
    }

    // MARK: - 열거형 표시 라벨
    //
    // `FitMode.label` / `SceneFPSCap.label` 은 `String` 을 돌려주므로 `Text($0.label)` 이
    // 비현지화 오버로드로 해석된다 — 영어 시스템에서도 한국어로 남고, 그 리터럴은 스캔
    // 패턴에도 안 걸린다(청사진 §5.0·§5.3). 그래서 표시 라벨만 이 화면이 `Text` 리터럴로
    // 들고, 열거형은 저장 값의 출처로 남긴다.
    //
    // **[정정 r3-M23] 이 선택을 정당화하던 근거 두 개가 지금은 둘 다 거짓이다.**
    //  ① "커버리지 오라클의 스캔 루트는 `Sources/Waple` 하나라 `WapleRender` 에서 감싸면
    //     키가 스캔되지 않는다" — 스캔 루트는 2026-08-25 에 `Sources/` 전체로 넓어졌다
    //     (`LocalizationCoverageTests` 의 `hangulUILiterals` 독스트링이 그 변경을 적어 둔다).
    //     이제 `WapleRender` 에서 감싸도 키가 스캔되므로 `testNoOrphanTranslations` 는 안 깨진다.
    //  ② "같은 병이 `SettingsPresentation` 에도 있다" — 그쪽 `volumeSteps`·`occlusionOptions`
    //     는 이미 `NSLocalizedString` 으로 생산 지점에서 완성해 넘긴다(`AppLogic.swift` 의
    //     `SettingsPresentation` 머리말이 그 판단을 적어 둔다).
    // 즉 지금 이 자리의 `Text` 리터럴은 **어쩔 수 없어서가 아니라 아직 안 옮겨서** 남아 있다.
    // 옮기려면 `FitMode.label`/`SceneFPSCap.label` 쪽을 `SettingsPresentation` 과 같은 형태로
    // 고치고 여기 라벨 함수를 지우면 된다(이번 라운드 범위 밖 — 그 두 열거형은 다른 소유다).

    private static func fitLabel(_ mode: FitMode) -> Text {
        switch mode {
        case .fit: return Text("맞춤 (전체 표시)")
        case .fill: return Text("채움 (꽉 채움)")
        case .stretch: return Text("늘이기")
        }
    }

    private static func fpsLabel(_ cap: SceneFPSCap) -> Text {
        switch cap {
        case .fps30: return Text("30 fps (절전)")
        case .fps60: return Text("60 fps (부드러움)")
        }
    }

    private var playlistSection: some View {
        let playlistId = vm.selectedPlaylistId
        return Section {
            Picker("저장된 재생목록", selection: Binding(get: { vm.selectedPlaylistId }, set: { vm.selectPlaylist($0) })) {
                ForEach(vm.savedPlaylists, id: \.id) { Text($0.name).tag($0.id) }
            }
            TextField("재생목록 이름", text: Binding(get: { vm.playlistName },
                set: { vm.editPlaylistName($0, id: playlistId) }))
                .id(playlistId)
            HStack {
                Button("새 재생목록") { vm.createPlaylist() }
                Button("이름 변경") { vm.renamePlaylist(id: playlistId) }
                Button("재생목록 삭제", role: .destructive) { vm.removePlaylist(id: playlistId) }
                    .disabled(vm.savedPlaylists.count < 2)
            }
            Toggle("자동 전환",
                   isOn: Binding(get: { vm.playlistEnabled }, set: { value in vm.updatePlaylist(id: playlistId) { $0.enabled = value } }))
            Picker("전환 방식", selection: Binding(get: { vm.playlistConfiguration.mode },
                set: { mode in vm.updatePlaylist(id: playlistId) { $0.mode = mode } })) {
                Text("간격마다").tag(PlaylistMode.timer)
                Text("로그인할 때만").tag(PlaylistMode.logon)
                Text("시간대별").tag(PlaylistMode.daytime)
                Text("요일별").tag(PlaylistMode.dayOfWeek)
                Text("자동 전환 안 함").tag(PlaylistMode.never)
            }
            if vm.playlistConfiguration.mode == .logon {
                Text("macOS 로그인 항목으로 Waple이 시작될 때 한 번 전환합니다. 설정에서 로그인 시 자동 시작을 켜세요.")
                    .font(Typography.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("전환 간격(분)")
                TextField("전환 간격(분)", value: Binding(get: { vm.playlistConfiguration.delayMinutes },
                    set: { delay in vm.updatePlaylist(id: playlistId) { $0.delayMinutes = delay } }), format: .number)
                    .frame(width: 100)
            }
            .font(Typography.metricBody)   // 자리수가 바뀌어도 라벨 폭이 튀지 않게
            .disabled(!vm.playlistEnabled || vm.playlistConfiguration.mode != .timer)
            Toggle("셔플(무작위 순서)",
                   isOn: Binding(get: { vm.playlistShuffle }, set: { value in vm.updatePlaylist(id: playlistId) { $0.shuffle = value } }))
            Toggle("동영상이 끝나면 전환", isOn: Binding(get: { vm.playlistConfiguration.videoSequence },
                set: { value in vm.updatePlaylist(id: playlistId) { $0.videoSequence = value } }))
                .disabled(vm.playlistConfiguration.mode != .timer)
            Toggle("일시정지 중에도 전환", isOn: Binding(get: { vm.playlistConfiguration.updateOnPause },
                set: { value in vm.updatePlaylist(id: playlistId) { $0.updateOnPause = value } }))
            Toggle("시작할 때 첫 배경 적용", isOn: Binding(get: { vm.playlistConfiguration.beginFirst },
                set: { value in vm.updatePlaylist(id: playlistId) { $0.beginFirst = value } }))
                .disabled(vm.playlistConfiguration.mode != .timer)
            Toggle("첫 배경을 인트로로 한 번 재생", isOn: Binding(get: { vm.playlistConfiguration.playIntro },
                set: { value in vm.updatePlaylist(id: playlistId) { $0.playIntro = value } }))
                .disabled(!vm.playlistConfiguration.beginFirst || vm.playlistConfiguration.mode != .timer)
            playlistSlots
            if vm.playlistConfiguration.mode == .dayOfWeek && vm.playlistConfiguration.ids.count > 7 {
                Text("요일별 재생은 앞의 일곱 항목을 사용합니다.").font(Typography.caption)
            }
        } header: {
            Text("재생목록")
        } footer: {
            Text("항목 추가는 라이브러리 타일 우클릭 → 재생목록.")
                .font(Typography.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var playlistSlots: some View {
        let playlistId = vm.selectedPlaylistId
        if !vm.playlistConfiguration.ids.isEmpty {
            let endpoints = vm.playlistConfiguration.effectiveDaytimeEnds
            ForEach(Array(vm.playlistConfiguration.ids.enumerated()), id: \.element) { index, id in
                VStack(alignment: .leading) {
                    HStack {
                        if vm.playlistConfiguration.mode == .dayOfWeek {
                            let weekdays = Calendar.current.weekdaySymbols
                            Text(weekdays[(Calendar.current.firstWeekday - 1 + index) % 7])
                        }
                        Text(vm.playlistTitle(for: id)).lineLimit(1)
                        Spacer()
                        Button { vm.movePlaylistEntry(id, offset: -1, playlistId: playlistId) } label: {
                            Label("위로", systemImage: "chevron.up")
                        }.disabled(index == 0)
                        Button { vm.movePlaylistEntry(id, offset: 1, playlistId: playlistId) } label: {
                            Label("아래로", systemImage: "chevron.down")
                        }.disabled(index == vm.playlistConfiguration.ids.count - 1)
                    }
                    let presets = vm.playlistPresetOptions(for: id)
                    let selected = vm.playlistConfiguration.presetIDs[id] ?? ""
                    if !presets.isEmpty || !selected.isEmpty {
                        Picker("배경 프리셋", selection: Binding(get: { selected },
                            set: { vm.setPlaylistPreset($0, for: id, playlistId: playlistId) })) {
                            Text("원본 사용").tag("")
                            ForEach(presets, id: \.id) { preset in
                                Text(preset.title).tag(preset.id)
                            }
                            if !selected.isEmpty, !presets.contains(where: { $0.id == selected }) {
                                Text("사용할 수 없는 프리셋").tag(selected).disabled(true)
                            }
                        }
                    }
                    if vm.playlistConfiguration.mode == .daytime {
                        let end = endpoints[index]
                        HStack {
                            Slider(value: Binding(get: { Double(end) },
                                set: { vm.setDaytimeEnd(entryId: id, value: Float($0), playlistId: playlistId) }), in: 0...1, step: 1.0 / 1440) {
                                Text("시간대 종료")
                            }.disabled(index == vm.playlistConfiguration.ids.count - 1)
                            let minutes = safeInt(Double(end * 1440)) ?? 0
                            Text(String(format: "%02d:%02d", minutes / 60, minutes % 60))
                                .font(Typography.metricBody)
                        }
                    }
                }
            }
        }
    }

    private var transitionSection: some View {
        let playlistId = vm.selectedPlaylistId
        return Section {
            Picker("재생목록 전환 효과", selection: Binding(
                get: { vm.playlistConfiguration.transitionConfigValue },
                set: { value in vm.updatePlaylist(id: playlistId) { $0.transitionConfigValue = value } })) {
                ForEach(PlaylistTransitionKind.allCases, id: \.self) { kind in
                    Text(kind.weDisplayName).tag(kind.weConfigValue)
                }
            }
            Stepper(String(format: NSLocalizedString("전환 시간: %lld밀리초", comment: "전환 시간"),
                           vm.playlistConfiguration.transitionTimeMillis), value: Binding(
                get: { vm.playlistConfiguration.transitionTimeMillis },
                set: { value in vm.updatePlaylist(id: playlistId) { $0.transitionTimeMillis = value } }), in: 0...3000, step: 50)
            if vm.playlistConfiguration.transitionConfigValue == PlaylistTransitionKind.random.weConfigValue {
                DisclosureGroup("무작위 전환에 포함할 효과") {
                    ForEach(PlaylistTransitionKind.allEffects, id: \.self) { kind in
                        Toggle(isOn: Binding(get: {
                            let pool = vm.playlistConfiguration.transitionPool
                            return pool.isEmpty || pool.contains(kind.weConfigValue)
                        }, set: { included in
                            vm.updatePlaylist(id: playlistId) { configuration in
                                var pool = configuration.transitionPool.isEmpty
                                    ? PlaylistTransitionKind.allEffects.map(\.weConfigValue) : configuration.transitionPool
                                if included && !pool.contains(kind.weConfigValue) { pool.append(kind.weConfigValue) }
                                if !included && pool.count > 1 { pool.removeAll { $0 == kind.weConfigValue } }
                                configuration.transitionPool = pool
                            }
                        })) { Text(kind.weDisplayName) }
                    }
                }
            }
            Picker("직접 선택할 때 전환 효과", selection: Binding(get: { vm.browseTransition },
                set: { vm.setBrowseTransition($0) })) {
                ForEach(PlaylistTransitionKind.allCases, id: \.self) { kind in
                    Text(kind.weDisplayName).tag(kind.weConfigValue)
                }
            }
            Stepper(String(format: NSLocalizedString("직접 선택 전환 시간: %lld밀리초", comment: "수동 전환 시간"),
                           vm.browseTransitionTime), value: Binding(get: { vm.browseTransitionTime },
                set: { vm.setBrowseTransitionTime($0) }), in: 0...3000, step: 50)
        } header: { Text("배경 전환") }
    }

    /// w5d-settings-ia: 음량/배속 조절은 재생 컨텍스트를 이미 아는 하단 Now Playing 바(스피커
    /// 아이콘)로 이관됐다 — 여기는 그 위치를 알려주는 안내로 축소(전역 설정 창에 묻혀 미디어
    /// 플레이어 기대를 배신하던 문제 해소).
    private var videoSection: some View {
        Section {
            Label("동영상이 적용 중일 때 메인 창 하단의 스피커 아이콘에서 조절합니다.", systemImage: "speaker.wave.2")
                .font(Typography.caption).foregroundStyle(.secondary)
        } header: {
            Text("동영상")
        }
    }

    private var systemSection: some View {
        Section {
            Toggle("로그인 시 시작",
                   isOn: Binding(get: { vm.loginEnabled }, set: { vm.setLogin($0) }))
            LabeledContent("화면보호기") {
                HStack(spacing: Space.controlGap) {
                    Text(saver.label).foregroundStyle(.secondary)
                    // 삼항으로 String 을 고르면 두 리터럴 다 스캔에 안 걸린다(§5.3) — Text 를 고른다.
                    Button { vm.toggleSaver() } label: {
                        vm.saverSelected ? Text("끄기") : Text("켜기")
                    }
                    .disabled(!saver.canToggle)
                }
            }
            Toggle("화면보호기에 정지 이미지 허용", isOn: Binding(
                get: { vm.saverSnapshots }, set: { vm.setSaverSnapshots($0) }))
                .disabled(!saver.canToggle)
            Text("재생 가능한 동영상이 없으면 이미지·장면·웹의 한 프레임을 저장해 표시합니다. 웹에 보이는 개인 정보도 포함될 수 있습니다.")
                .font(Typography.caption).foregroundStyle(.secondary)
            if let message = vm.statusMessage {
                // 이 문자열은 **생산 지점(SettingsViewModel)에서 이미 현지화됐다** — Text(String)
                // 오버로드는 번역하지 않으므로 여기서 감싸 봐야 늦다(청사진 §5.0 의 권장 (a)).
                //
                // **[r3-M37] 빨강이 아니다.** 종전엔 `ColorRole.destructive` 로 무조건 그렸고,
                // `AppDelegate.notify` 가 그 사실을 "이 채널은 실패 전용" 의 근거로 인용했다.
                // 그런데 그 채널에는 성공 문구도 들어온다 — `StillWallpaperNotice.message` 는
                // 전 화면 성공 시 "정지 배경으로 설정했습니다" 를 돌려주고 그것도 여기로 흐른다.
                // 즉 **성공을 빨강으로** 그리고 있었다. 심각도를 실어 나를 자리가 없으므로
                // (`SettingsViewModel.statusMessage` 는 문자열 하나다) 색으로 심각도를 주장하지
                // 않는다 — 같은 문구를 받는 라이브러리 배너도 중립 스타일이라 그쪽과도 맞는다.
                Text(message).font(Typography.caption).foregroundStyle(.primary)
            }
        } header: {
            Text("시스템 연동")
        }
    }

    /// 정적 배경 동기화(자동·지속)와 정지 배경 설정(수동·1회)을 동작 중심 라벨로 묶은 하위 섹션
    /// (w5d-settings-ia) — 거의 동일한 명칭의 두 기능이 "시스템 연동"에 나란히 있어 자동 vs 수동
    /// 차이와 "둘 다 실제 바탕화면을 덮어쓴다"는 관계가 전달되지 않던 문제.
    private var desktopSyncSection: some View {
        Section {
            Toggle("배경을 바탕화면에도 자동 반영",
                   isOn: Binding(get: { vm.stillSync }, set: { vm.setStillSync($0) }))
                .help("적용 성공 시 정지 이미지를 실제 바탕화면에도 반영합니다. 끄면 원본을 복원합니다.")
            Button("지금 바탕화면으로 한 번 굽기") { vm.makeStillNow() }
                .help("현재 배경에서 정지 이미지를 만들어 모든 화면의 바탕화면으로 지정합니다(1회) — 위 자동 반영과 무관하게 즉시 동작합니다.")
        } header: {
            Text("바탕화면 반영")
        } footer: {
            Text("위는 배경이 바뀔 때마다 자동으로, 아래는 지금 한 번만 실제 macOS 바탕화면에 반영합니다.")
                .font(Typography.caption).foregroundStyle(.secondary)
        }
    }

    private var assetsSection: some View {
        Section {
            LabeledContent("기본 에셋 폴더") {
                HStack(spacing: Space.controlGap) {
                    // 경로는 런타임 데이터라 번역 대상이 아니다. 미지정 폴백 문구는
                    // SettingsViewModel 이 NSLocalizedString 으로 만들어 넘긴다.
                    Text(vm.baseAssetsPath)
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    Button("변경…") { vm.chooseBaseAssets() }
                }
            }
            LabeledContent("ffmpeg") {
                Text(vm.ffmpegStatus)
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
        } header: {
            Text("에셋·도구")
        } footer: {
            Text("일부 씬은 Wallpaper Engine 공유 에셋(assets) 폴더의 텍스처를 참조합니다.")
                .font(Typography.caption).foregroundStyle(.secondary)
        }
    }

    private var saver: (label: String, canToggle: Bool) {
        SettingsPresentation.saverStatus(bundled: vm.saverBundled, selected: vm.saverSelected)
    }
}
